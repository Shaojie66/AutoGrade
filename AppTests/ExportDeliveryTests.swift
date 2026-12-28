import AutoGradeCore
import XCTest

/// What the app's export leaves on disk (CLAUDE.md 导出): after a passed and a
/// failed check, and when the target is the open video itself.
final class ExportDeliveryTests: XCTestCase {
    private let fm = FileManager.default
    private let clip = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/synthetic_shots.mp4")
    private var dir: URL!

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("autograde-delivery-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: dir)   // this test's own temporary directory
    }

    @discardableResult
    private func file(_ name: String, _ text: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func text(_ name: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }

    private func deliver(passed: Bool, staged: URL?) throws -> ExportOutcome {
        var report = ExportReport()
        if !passed { report.failures = ["made to fail"] }
        return try Engine.deliver(report, staged: staged, output: dir.appendingPathComponent("a.mov"),
                                  srt: (url: dir.appendingPathComponent("a.srt"), text: "new srt"), cubes: dir,
                                  cubeFiles: [dir.appendingPathComponent("a_shot00.cube")]) { staging in
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let cube = staging.appendingPathComponent("a_shot00.cube")
            try "new cube".write(to: cube, atomically: true, encoding: .utf8)
            return [cube]
        }
    }

    func testPassedCheckReplacesWhatWasConfirmed() throws {
        try file("a.mov", "old"); try file("a.srt", "old srt"); try file("a_shot00.cube", "old cube")
        let done = try deliver(passed: true, staged: try file(".staged.mov", "new"))
        XCTAssertEqual(done.file.lastPathComponent, "a.mov")
        XCTAssertTrue(done.heldBack.isEmpty)
        XCTAssertEqual(text("a.mov"), "new")
        XCTAssertEqual(text("a.srt"), "new srt")
        XCTAssertEqual(text("a_shot00.cube"), "new cube")
    }

    func testFailedCheckReplacesNothing() throws {
        try file("a.mov", "old"); try file("a.srt", "old srt"); try file("a_shot00.cube", "old cube")
        let done = try deliver(passed: false, staged: try file(".staged.mov", "new"))
        XCTAssertEqual(done.file.lastPathComponent, "a_check-failed.mov")
        XCTAssertEqual(done.heldBack.map(\.lastPathComponent), ["a.mov", "a.srt", "a_shot00.cube"])
        XCTAssertEqual(text("a.mov"), "old")
        XCTAssertEqual(text("a.srt"), "old srt")
        XCTAssertEqual(text("a_shot00.cube"), "old cube")
        XCTAssertEqual(text("a_check-failed.mov"), "new")
        for language in [S.exportHeldBack(done.heldBack, newVideo: done.file).en, S.exportHeldBack(done.heldBack, newVideo: done.file).zh] {
            XCTAssertTrue(language.contains(done.file.path), "the alert says where the new video is")
        }
    }

    func testFailedCheckOnANewFileKeepsItAndOnlyAddsNewFiles() throws {
        try file("a.mov", "new"); try file("a.srt", "old srt")
        let done = try deliver(passed: false, staged: nil)
        XCTAssertEqual(done.file.lastPathComponent, "a.mov")
        XCTAssertEqual(done.heldBack.map(\.lastPathComponent), ["a.srt"])
        XCTAssertEqual(text("a.mov"), "new")
        XCTAssertEqual(text("a.srt"), "old srt")
        XCTAssertEqual(text("a_shot00.cube"), "new cube")
    }

    func testAnUnfinishedCheckSaysWhereTheNewVideoIs() throws {
        let error = CocoaError(.fileReadCorruptFile)
        // a new file stays where it was asked for
        let new = try file("new.mov", "new")
        let fresh = try Engine.incomplete(error, staged: nil, output: new)
        XCTAssertEqual(fresh.file, new)
        XCTAssertFalse(fresh.keptOld)
        XCTAssertEqual(text("new.mov"), "new")
        // one meant to replace a file is kept beside it
        let old = try file("old.mov", "old")
        let beside = try Engine.incomplete(error, staged: try file(".staged.mov", "newer"), output: old)
        XCTAssertEqual(beside.file.lastPathComponent, "old_check-failed.mov")
        XCTAssertTrue(beside.keptOld)
        XCTAssertEqual(text("old.mov"), "old")
        XCTAssertEqual(text("old_check-failed.mov"), "newer")
        for e in [fresh, beside] {
            let copy = S.checkIncomplete(e)
            XCTAssertTrue(copy.en.contains(e.file.path) && copy.zh.contains(e.file.path), "the alert says where")
        }
    }

    func testTheAlertForAFailedReplacementSaysWhereTheNewVideoIs() throws {
        let old = try file("old.mov", "old"), staged = try file(".staged.mov", "new")
        XCTAssertThrowsError(try OutputFiles.settle(staged, replacing: old, passed: true,
                                                    swap: { _, _ in throw CocoaError(.fileWriteNoPermission) })) {
            guard let e = $0 as? OutputFiles.ReplaceFailed, let new = e.newFile else { return XCTFail("\($0)") }
            let copy = S.replaceFailed(e)
            XCTAssertTrue(copy.en.contains(new.path) && copy.zh.contains(new.path))
        }
    }

    func testTheAlertForAFailedCoverSaysWhereItIs() throws {
        let url = dir.appendingPathComponent("a.png"), pixels = [UInt8](repeating: 100, count: 16 * 16 * 4)
        _ = try CoverWriter.write(bgra: pixels, width: 16, height: 16, to: url, format: .png)
        let check = try CoverWriter.write(bgra: pixels, width: 16, height: 16, to: url, format: .png, overwrite: true) {
            CoverWriter.recheck($0, bgra: [UInt8](repeating: 1, count: 16 * 16 * 4), width: 16, height: 16, format: .png)
        }
        XCTAssertEqual(check.url.lastPathComponent, "a_check-failed.png")
        for copy in [S.coverFailure(check), S.coversStopped(CoversStopped(failed: [check], reason: nil)),
                     S.coversStopped(CoversStopped(failed: [check], reason: "disk full"))] {
            XCTAssertTrue(copy.en.contains(check.url.path) && copy.zh.contains(check.url.path))
        }
    }

    /// The whole export, on a copy of a fixture. Reads the installed styles, writes only in `dir`.
    func testTheOpenVideoIsNeverReplacedButAnotherFileIs() async throws {
        let source = dir.appendingPathComponent("source.mp4")
        try fm.copyItem(at: clip, to: source)
        let link = dir.appendingPathComponent("link.mov")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "source.mp4")
        let before = try Data(contentsOf: source)
        let engine = try Engine()
        _ = try await engine.open(source, style: StyleCatalog.builtinID) { _ in }
        for target in [source, link] {
            do {
                _ = try await engine.export(to: target, codec: .hevc, audio: false, cubes: dir, burnSubtitles: false, srt: nil,
                                            progress: { _ in }, checking: {})
                XCTFail("\(target.lastPathComponent) was accepted")
            } catch let conflict as OutputFiles.Conflict {
                XCTAssertTrue(conflict.otherIsInput)
            }
        }
        XCTAssertEqual(try Data(contentsOf: source), before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), ["link.mov", "source.mp4"], "nothing was written")

        let old = try file("old.mov", "old")
        let done = try await engine.export(to: old, codec: .hevc, audio: false, cubes: nil, burnSubtitles: false, srt: nil,
                                           progress: { _ in }, checking: {})
        XCTAssertTrue(done.report.passed, "\(done.report.failures)")
        XCTAssertEqual(done.file, old)
        XCTAssertGreaterThan(try Data(contentsOf: old).count, 1000, "replaced by the export")
    }
}
