import AppKit
import Observation
import OSLog

/// Looks for a newer release on GitHub. It only ever opens the download page; nothing is installed by itself.
@MainActor @Observable
final class UpdateChecker {
    static let downloadPage = URL(string: "https://github.com/GreyNinja92/Flick/releases/latest")!

    let current: String
    /// The newer version, if there is one.
    private(set) var available: String?

    @ObservationIgnored private let fetch: () async throws -> Data
    @ObservationIgnored private var scheduler: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(subsystem: "local.appletvremote", category: "updates")

    init(
        current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
        fetch: @escaping () async throws -> Data = UpdateChecker.fetchLatestRelease
    ) {
        self.current = current
        self.fetch = fetch
    }

    /// Checks now and then once a day.
    func schedule() {
        scheduler?.cancel()
        scheduler = Task {
            while !Task.isCancelled {
                // Try again sooner if it failed, since the Mac may have been offline.
                let succeeded = (try? await check()) != nil
                try? await Task.sleep(for: .seconds(succeeded ? 86_400 : 3_600))
            }
        }
    }

    func check() async throws {
        struct Release: Decodable { let tag_name: String }
        do {
            let tag = try JSONDecoder().decode(Release.self, from: try await fetch()).tag_name
            guard let latest = Self.numbers(in: tag), let ours = Self.numbers(in: current) else {
                throw URLError(.cannotParseResponse)
            }
            let version = latest.map(String.init).joined(separator: ".")
            available = Self.isNewer(latest, than: ours) ? version : nil
            logger.notice("Latest version is \(version, privacy: .public), this is \(self.current, privacy: .public)")
        } catch {
            logger.notice("Update check failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    func openDownloadPage() { NSWorkspace.shared.open(Self.downloadPage) }

    /// "v1.10" → [1, 10], or nil if it isn't a version.
    static func numbers(in tag: String) -> [Int]? {
        let parts = tag.drop { $0 == "v" }.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return parts.contains(nil) ? nil : parts.compactMap { $0 }
    }

    static func isNewer(_ a: [Int], than b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let (x, y) = (i < a.count ? a[i] : 0, i < b.count ? b[i] : 0)
            if x != y { return x > y }
        }
        return false
    }

    private static func fetchLatestRelease() async throws -> Data {
        var request = URLRequest(
            url: URL(string: "https://api.github.com/repos/GreyNinja92/Flick/releases/latest")!,
            cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Flick", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
