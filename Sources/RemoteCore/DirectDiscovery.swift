import Foundation
import Network
import OSLog

public struct DiscoveredAppleTV: Equatable, Sendable {
    /// Stays the same when the Apple TV is renamed or gets a new address.
    public let id: String
    public let name: String
    public let endpoint: NWEndpoint

    /// `id` is the advertised `rpMRtID`. Without one, the name has to do.
    public init(id: String?, name: String, endpoint: NWEndpoint) {
        self.id = id ?? name
        self.name = name
        self.endpoint = endpoint
    }
}

/// Finds Apple TVs by asking each address on the local network directly.
///
/// Bonjour relies on multicast, which some routers and network filters drop between devices.
/// The same question sent straight to an Apple TV still gets an answer.
public enum DirectDiscovery {
    private static let service = ["_companion-link", "_tcp", "local"]

    public static func scan(onFound: @escaping @MainActor (DiscoveredAppleTV) -> Void = { _ in }) async -> [DiscoveredAppleTV] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { 
                continuation.resume(returning: query(neighbors()) { found in
                    DispatchQueue.main.async { onFound(found) }
                })
            }
        }
    }

    /// Other addresses on this Mac's networks, limited to the surrounding 256 on larger ones.
    private static func neighbors() -> Set<UInt32> {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: Set<UInt32> = [], own: Set<UInt32> = []
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let interface = item?.pointee, let address = interface.ifa_addr, let mask = interface.ifa_netmask,
                address.pointee.sa_family == UInt8(AF_INET),
                Int32(interface.ifa_flags) & (IFF_UP | IFF_LOOPBACK | IFF_POINTOPOINT) == IFF_UP
            else { continue }
            func value(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            let ip = value(address), netmask = value(mask) | 0xFFFF_FF00
            let network = ip & netmask, broadcast = network | ~netmask
            own.insert(ip)
            if broadcast > network + 1 { found.formUnion(network + 1..<broadcast) }
        }
        return found.subtracting(own)
    }

    private static func query(
        _ addresses: Set<UInt32>, onFound: (DiscoveredAppleTV) -> Void
    ) -> [DiscoveredAppleTV] {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return [] }
        defer { close(descriptor) }
        // Network filters hold packets until they've approved them. That can fill the send buffer, so make it
        // large enough for every question, and never block on it.
        var bufferSize: Int32 = 1 << 18
        setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return [] }

        // One question: PTR records for the service, with a unicast reply requested.
        var question = Data([0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in service { question += [UInt8(label.utf8.count)] + Data(label.utf8) }
        question += [0, 0, 12, 0x80, 1]

        var found: [UInt32: DiscoveredAppleTV] = [:]
        var buffer = [UInt8](repeating: 0, count: 9000)
        var unsent = 0

        /// Returns false if the packet has to wait.
        func ask(_ ip: UInt32) -> Bool {
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = UInt16(5353).bigEndian
            target.sin_addr.s_addr = ip.bigEndian
            let sent = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                    question.withUnsafeBytes {
                        sendto(descriptor, $0.baseAddress, $0.count, 0, target, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            return sent >= 0 || (errno != EAGAIN && errno != ENOBUFS)
        }

        /// Returns false once there's nothing left to read.
        func readReply() -> Bool {
            var sender = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &buffer, buffer.count, 0, $0, &size)
                }
            }
            guard count >= 0 else { return false }
            let ip = UInt32(bigEndian: sender.sin_addr.s_addr)
            guard addresses.contains(ip), found[ip] == nil, let device = parse(Array(buffer[..<count])),
                let port = NWEndpoint.Port(rawValue: device.port),
                let host = withUnsafeBytes(of: sender.sin_addr, { IPv4Address(Data($0)) })
            else { return true }
            let appleTV = DiscoveredAppleTV(
                id: device.id, name: device.name, endpoint: .hostPort(host: .ipv4(host), port: port))
            found[ip] = appleTV
            onFound(appleTV)
            return true
        }

        // Asked twice, since a sleeping Wi-Fi radio can miss the first one.
        for _ in 0..<2 {
            var waiting = addresses.filter { found[$0] == nil }
            let deadline = Date().addingTimeInterval(0.8)
            while case let left = deadline.timeIntervalSinceNow, left > 0 {
                let events = Int16(waiting.isEmpty ? POLLIN : POLLIN | POLLOUT)
                var ready = pollfd(fd: descriptor, events: events, revents: 0)
                guard poll(&ready, 1, Int32(left * 1000) + 1) > 0 else { continue }
                if Int32(ready.revents) & POLLIN != 0 { while readReply() {} }
                if Int32(ready.revents) & POLLOUT != 0 {
                    while let ip = waiting.first, ask(ip) { waiting.remove(ip) }
                    if !waiting.isEmpty { usleep(2000) }
                }
            }
            unsent = waiting.count
        }
        if unsent > 0 {
            Logger(subsystem: "local.appletvremote", category: "discovery")
                .notice("\(unsent) questions couldn't be sent; a network filter may be holding them")
        }
        return Array(found.values)
    }

    /// Reads an Apple TV's details from a DNS reply, or nil if it's from anything else.
    static func parse(_ bytes: [UInt8]) -> (id: String?, name: String, port: UInt16)? {
        var position = 0

        func number(_ at: Int) -> Int? {
            bytes.indices.contains(at + 1) ? Int(bytes[at]) << 8 | Int(bytes[at + 1]) : nil
        }

        func readName() -> [String]? {
            var labels: [String] = [], cursor = position, end: Int?
            for _ in 0..<64 {
                guard bytes.indices.contains(cursor) else { return nil }
                let length = Int(bytes[cursor])
                if length >= 0xC0 { // pointer to a name elsewhere in the message
                    guard let pointer = number(cursor) else { return nil }
                    end = end ?? cursor + 2
                    cursor = pointer & 0x3FFF
                } else if length == 0 {
                    position = end ?? cursor + 1
                    return labels
                } else {
                    guard cursor + 1 + length <= bytes.count else { return nil }
                    labels.append(String(decoding: bytes[cursor + 1..<cursor + 1 + length], as: UTF8.self))
                    cursor += 1 + length
                }
            }
            return nil
        }

        guard let questions = number(4), let answers = number(6), let authorities = number(8), let extras = number(10)
        else { return nil }
        position = 12
        for _ in 0..<questions {
            guard readName() != nil else { return nil }
            position += 4
        }
        var ports: [String: UInt16] = [:], appleTVs: Set<String> = [], ids: [String: String] = [:]
        for _ in 0..<answers + authorities + extras {
            guard let name = readName(), let type = number(position), let length = number(position + 8) else { break }
            let start = position + 10, end = start + length
            guard end <= bytes.count else { break }
            position = end
            guard name.count == 4, name.dropFirst().map({ $0.lowercased() }) == service else { continue }
            if type == 33, length >= 6, let port = number(start + 4) {
                ports[name[0]] = UInt16(port)
            } else if type == 16 {
                var cursor = start
                while cursor < end {
                    let next = cursor + 1 + Int(bytes[cursor])
                    guard next <= end else { break }
                    let entry = String(decoding: bytes[cursor + 1..<next], as: UTF8.self)
                    if entry.hasPrefix("rpMd=AppleTV") { appleTVs.insert(name[0]) }
                    if entry.hasPrefix("rpMRtID=") { ids[name[0]] = String(entry.dropFirst(8)) }
                    cursor = next
                }
            }
        }
        guard let name = appleTVs.first(where: { ports[$0] != nil }) else { return nil }
        return (ids[name], name, ports[name]!)
    }
}
