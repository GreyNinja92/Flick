import XCTest
@testable import Flick

@MainActor
final class UpdateCheckerTests: XCTestCase {
    private func checker(current: String, latest: String) -> UpdateChecker {
        UpdateChecker(current: current, fetch: { Data(#"{"tag_name": "\#(latest)"}"#.utf8) })
    }

    func testFindsOnlyNewerVersions() async throws {
        let cases: [(String, String, String?)] = [
            ("1.0", "v1.1", "1.1"), ("1.9", "v1.10", "1.10"), ("1.0", "2", "2"), ("1.0", "v1.0.1", "1.0.1"),
            ("1.0", "v1.0", nil), ("1.0", "v1.0.0", nil), ("1.1", "v1.0", nil), ("1.10", "v1.9", nil),
        ]
        for (current, latest, expected) in cases {
            let checker = checker(current: current, latest: latest)
            try await checker.check()
            XCTAssertEqual(checker.available, expected, "\(current) → \(latest)")
        }
    }

    func testBadRepliesAreErrors() async {
        for latest in ["nightly", "v1.x", "", "v1..2"] {
            let checker = checker(current: "1.0", latest: latest)
            do {
                try await checker.check()
                XCTFail("accepted \(latest)")
            } catch { XCTAssertNil(checker.available) }
        }
    }

    func testScheduleChecksRightAway() async throws {
        let checker = checker(current: "1.0", latest: "v1.1")
        checker.schedule()
        let deadline = Date().addingTimeInterval(5)
        while checker.available == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(checker.available, "1.1")
    }
}
