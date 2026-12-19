import CryptoKit
import Foundation

/// The 3072-bit prime from RFC 3526 (group 15), used with generator 5.
private let primeHex = """
    FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74
    020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437
    4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED
    EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05
    98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB
    9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B
    E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718
    3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33
    A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7
    ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864
    D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2
    08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
    """

/// Fixed-width arithmetic modulo the 3072-bit SRP prime (little-endian limbs, Montgomery form internally).
enum Mod3072 {
    typealias Limbs = [UInt64]
    static let byteCount = 384
    private static let count = 48

    static let primeBytes: Data = {
        let hex = Array(primeHex.filter(\.isHexDigit))
        return Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(String(hex[$0...$0 + 1]), radix: 16)! })
    }()
    private static let n = limbs(primeBytes)
    /// -n⁻¹ mod 2⁶⁴, by Newton iteration.
    private static let nInverse: UInt64 = {
        var x: UInt64 = 1
        for _ in 0..<6 { x = x &* (2 &- n[0] &* x) }
        return 0 &- x
    }()
    /// R² mod n, where R = 2³⁰⁷².
    private static let rSquared: Limbs = {
        var x = small(1)
        for _ in 0..<(2 * 64 * count) { x = add(x, x) }
        return x
    }()

    static func small(_ value: UInt64) -> Limbs {
        var out = Limbs(repeating: 0, count: count)
        out[0] = value
        return out
    }

    /// Parses up to 384 big-endian bytes.
    static func limbs(_ data: Data) -> Limbs {
        var out = Limbs(repeating: 0, count: count)
        for (i, byte) in data.reversed().prefix(byteCount).enumerated() {
            out[i / 8] |= UInt64(byte) << UInt64(8 * (i % 8))
        }
        return out
    }

    /// Serializes to exactly 384 big-endian bytes.
    static func bytes(_ x: Limbs) -> Data {
        Data((0..<byteCount).reversed().map { UInt8(truncatingIfNeeded: x[$0 / 8] >> UInt64(8 * ($0 % 8))) })
    }

    static func isZero(_ x: Limbs) -> Bool { reduce(x).allSatisfy { $0 == 0 } }

    static func reduce(_ x: Limbs) -> Limbs {
        let (diff, borrow) = rawSubtract(x, n)
        return borrow ? x : diff
    }

    static func add(_ a: Limbs, _ b: Limbs) -> Limbs {
        var out = a
        var carry: UInt64 = 0
        for i in 0..<count {
            let (s1, c1) = a[i].addingReportingOverflow(b[i])
            let (s2, c2) = s1.addingReportingOverflow(carry)
            out[i] = s2
            carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
        }
        let (diff, borrow) = rawSubtract(out, n)
        return carry == 1 || !borrow ? diff : out
    }

    static func subtract(_ a: Limbs, _ b: Limbs) -> Limbs {
        add(a, rawSubtract(n, b).0)
    }

    static func multiply(_ a: Limbs, _ b: Limbs) -> Limbs {
        montgomery(montgomery(a, rSquared), b)
    }

    /// `exponent` is big-endian bytes of any length.
    static func power(_ base: Limbs, _ exponent: Data) -> Limbs {
        let b = montgomery(base, rSquared)
        var result = montgomery(small(1), rSquared)
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = montgomery(result, result)
                if byte >> UInt8(bit) & 1 == 1 { result = montgomery(result, b) }
            }
        }
        return montgomery(result, small(1))
    }

    private static func rawSubtract(_ a: Limbs, _ b: Limbs) -> (Limbs, Bool) {
        var out = a
        var borrow: UInt64 = 0
        for i in 0..<count {
            let (d1, b1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            out[i] = d2
            borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
        return (out, borrow == 1)
    }

    /// a·b·R⁻¹ mod n
    private static func montgomery(_ a: Limbs, _ b: Limbs) -> Limbs {
        var t = Limbs(repeating: 0, count: count + 2)
        a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in
                n.withUnsafeBufferPointer { n in
                    t.withUnsafeMutableBufferPointer { t in
                        for i in 0..<count {
                            var carry: UInt64 = 0
                            for j in 0..<count {
                                (carry, t[j]) = multiplyAdd(a[j], b[i], t[j], carry)
                            }
                            var (sum, overflow) = t[count].addingReportingOverflow(carry)
                            t[count] = sum
                            t[count + 1] = overflow ? 1 : 0

                            let m = t[0] &* nInverse
                            carry = multiplyAdd(m, n[0], t[0], 0).0
                            for j in 1..<count {
                                (carry, t[j - 1]) = multiplyAdd(m, n[j], t[j], carry)
                            }
                            (sum, overflow) = t[count].addingReportingOverflow(carry)
                            t[count - 1] = sum
                            t[count] = t[count + 1] + (overflow ? 1 : 0)
                        }
                    }
                }
            }
        }
        let low = Limbs(t[0..<count])
        let (diff, borrow) = rawSubtract(low, n)
        return t[count] == 1 || !borrow ? diff : low
    }

    @inline(__always)
    private static func multiplyAdd(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> (UInt64, UInt64) {
        var (high, low) = a.multipliedFullWidth(by: b)
        var overflow: Bool
        (low, overflow) = low.addingReportingOverflow(c)
        if overflow { high &+= 1 }
        (low, overflow) = low.addingReportingOverflow(d)
        if overflow { high &+= 1 }
        return (high, low)
    }
}

/// Client side of SRP-6a (3072-bit, SHA-512) as used by Apple's pair-setup.
struct SRPClient {
    let publicKey: Data
    let proof: Data
    let sessionKey: Data
    private let expectedServerProof: Data

    /// Returns nil if the server's public key is invalid.
    init?(username: String = "Pair-Setup", pin: String, salt: Data, serverPublicKey: Data) {
        let g = Mod3072.small(5)
        let serverKey = Mod3072.limbs(serverPublicKey)
        guard serverPublicKey.count <= Mod3072.byteCount, !Mod3072.isZero(serverKey) else { return nil }

        let k = Mod3072.limbs(Self.hash(Mod3072.primeBytes, Mod3072.bytes(g)))
        let x = Self.hash(salt, Self.hash(Data("\(username):\(pin)".utf8)))
        let base = Mod3072.subtract(Mod3072.reduce(serverKey), Mod3072.multiply(k, Mod3072.power(g, x)))

        // Implementations disagree on whether leading zero bytes are hashed, so
        // draw another key in the rare case that one would appear.
        var clientKey = Data(), secret = Data()
        repeat {
            let a = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            clientKey = Mod3072.bytes(Mod3072.power(g, a))
            let u = Self.hash(clientKey, Mod3072.bytes(serverKey))
            // base^(a + u·x)
            secret = Mod3072.bytes(Mod3072.multiply(
                Mod3072.power(base, a), Mod3072.power(Mod3072.power(base, u), x)))
        } while clientKey[0] == 0 || secret[0] == 0

        let key = Self.hash(secret)
        let group = Data(zip(Self.hash(Mod3072.primeBytes), Self.hash(Data([5]))).map { $0 ^ $1 })
        publicKey = clientKey
        sessionKey = key
        proof = Self.hash(group, Self.hash(Data(username.utf8)), salt, clientKey, serverPublicKey, key)
        expectedServerProof = Self.hash(clientKey, proof, key)
    }

    func verify(serverProof: Data) -> Bool { serverProof == expectedServerProof }

    private static func hash(_ parts: Data...) -> Data {
        var sha = SHA512()
        parts.forEach { sha.update(data: $0) }
        return Data(sha.finalize())
    }
}
