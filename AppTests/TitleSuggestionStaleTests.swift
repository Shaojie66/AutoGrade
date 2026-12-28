import AutoGradeCore
import XCTest

/// A title request that outlives its video (CLAUDE.md 封面 / 云端候选 / App): the
/// reply is held back until another video, or the same file again, is open.
/// Memory secret store, throwaway UserDefaults, no network.
@MainActor
final class TitleSuggestionStaleTests: XCTestCase {
    private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures")
    private var clipA: URL { fixtures.appendingPathComponent("synthetic_cover.mp4") }
    private var clipB: URL { fixtures.appendingPathComponent("synthetic_shots.mp4") }
    private var suite: String!
    private var defaults: UserDefaults!

    private final class MemorySecretStore: SecretStore, @unchecked Sendable {
        func read() -> String? { "sk-staletest-00112233445566778899" }
        func write(_ secret: String) throws {}
        func delete() throws {}
    }

    /// Every request waits until the test answers it, in any order.
    @MainActor
    private final class HeldTransport: TitleTransport {
        private(set) var sent: [URLRequest] = []
        private var waiting: [Int: CheckedContinuation<(data: Data, status: Int), any Error>] = [:]

        func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
            let n = sent.count
            sent.append(request)
            return try await withCheckedThrowingContinuation { waiting[n] = $0 }
        }

        func answer(_ n: Int, titles: [String]) throws {
            let content = String(decoding: try JSONSerialization.data(withJSONObject: ["titles": titles]), as: UTF8.self)
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
            waiting.removeValue(forKey: n)?.resume(returning: (data: data, status: 200))
        }

        func refuse(_ n: Int) {
            waiting.removeValue(forKey: n)?.resume(returning: (data: Data(), status: 401))
        }
    }

    override func setUp() async throws {
        suite = "autograde.staletests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func wait(_ what: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { XCTFail("timed out waiting for \(what)"); throw XCTSkip("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Long enough for an answered request to reach `Project`, had it been allowed to.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }

    private func project(_ transport: HeldTransport) -> Project {
        let settings = TitleSuggestionSettings(defaults: defaults, secrets: MemorySecretStore())
        settings.enabled = true
        return Project(stylesDirectory: nil, titleSettings: settings, titleTransport: transport)
    }

    private func open(_ url: URL, in p: Project) async throws {
        p.open(url)
        try await wait("analysis") { p.phase == .ready }
    }

    private func ask(_ p: Project, _ held: HeldTransport, topic: String, anotherBatch: Bool = false) async throws {
        let before = held.sent.count
        p.coverTopicText = topic
        p.suggestTitles(anotherBatch: anotherBatch)
        try await wait("the request") { held.sent.count == before + 1 }
    }

    private func assertUntouched(_ p: Project, _ message: String, line: UInt = #line) {
        XCTAssertEqual(p.titleCandidates, [], message, line: line)
        XCTAssertEqual(p.offeredTitles, [], message, line: line)
        XCTAssertNil(p.titleSuggestionError, message, line: line)
        XCTAssertFalse(p.suggestingTitles, message, line: line)
    }

    func testReopeningTheSameFileDropsTheOldCandidates() async throws {
        let held = HeldTransport(), p = project(held)
        try await open(clipA, in: p)
        try await ask(p, held, topic: "旧")
        try await open(clipA, in: p)
        assertUntouched(p, "a reopened file starts clean, with no request of its own")
        try held.answer(0, titles: ["旧候选"])
        try await settle()
        assertUntouched(p, "same path, but opened again")

        // nor do they reach the next request
        try await ask(p, held, topic: "新", anotherBatch: true)
        let body = String(decoding: try XCTUnwrap(held.sent[1].httpBody), as: UTF8.self)
        XCTAssertFalse(body.contains("旧候选"))
        try held.answer(1, titles: ["新候选"])
        try await wait("the new candidates") { !p.suggestingTitles }
        XCTAssertEqual(p.titleCandidates, ["新候选"])
        XCTAssertEqual(p.offeredTitles, ["新候选"])
    }

    func testGoingAwayAndBackDropsTheOldCandidates() async throws {
        let held = HeldTransport(), p = project(held)
        try await open(clipA, in: p)
        try await ask(p, held, topic: "旧")
        try await open(clipB, in: p)
        try await open(clipA, in: p)
        try held.answer(0, titles: ["旧候选"])
        try await settle()
        assertUntouched(p, "A, B, then A again")
    }

    func testALateErrorIsNotShownOnTheNextVideo() async throws {
        let held = HeldTransport(), p = project(held)
        try await open(clipA, in: p)
        try await ask(p, held, topic: "旧")
        try await open(clipB, in: p)
        held.refuse(0)
        try await settle()
        assertUntouched(p, "the refusal was for the other video")
    }

    func testTheOldRequestEndingLeavesTheNewOneRunning() async throws {
        let held = HeldTransport(), p = project(held)
        try await open(clipA, in: p)
        try await ask(p, held, topic: "旧")
        try await open(clipB, in: p)
        try await ask(p, held, topic: "新")
        try held.answer(0, titles: ["旧候选"])
        try await settle()
        XCTAssertTrue(p.suggestingTitles, "the new request is still under way")
        XCTAssertEqual(p.titleCandidates, [])
        try held.answer(1, titles: ["新候选"])
        try await wait("the new candidates") { !p.suggestingTitles }
        XCTAssertEqual(p.titleCandidates, ["新候选"])
        XCTAssertEqual(p.offeredTitles, ["新候选"])
    }

    func testNothingIsSentOnceTheVideoIsGone() async throws {
        let held = HeldTransport(), p = project(held)
        try await open(clipA, in: p)
        p.coverTopicText = "旧"
        p.suggestTitles()
        try await open(clipB, in: p)   // before the request was put together
        try await settle()
        XCTAssertTrue(held.sent.isEmpty)
        assertUntouched(p, "dropped before sending")
    }
}
