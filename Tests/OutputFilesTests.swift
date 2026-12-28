import AutoGradeCore
import XCTest

/// Exports never land on their own inputs, and a failed check never replaces a
/// file (CLAUDE.md 导出 / 不覆盖来源). Small text files stand in for the videos.
final class OutputFilesTests: XCTestCase {
    private let fm = FileManager.default
    private var dir: URL!
    private var video: URL!
    private var subtitles: URL!

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("autograde-outputs-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        video = try file("clip.mp4", "video")
        subtitles = try file("in.srt", "subtitles")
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

    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func assertConflict(_ outputs: [URL], input: Bool, _ message: String, line: UInt = #line) {
        XCTAssertThrowsError(try OutputFiles.checkDistinct(inputs: [video, subtitles], outputs: outputs), message, line: line) {
            XCTAssertEqual(($0 as? OutputFiles.Conflict)?.otherIsInput, input, "\(message): \($0)", line: line)
        }
    }

    func testSeparateFilesPass() throws {
        let old = try file("old.mov", "an earlier export")   // replacing it is not this check's business
        XCTAssertNoThrow(try OutputFiles.checkDistinct(inputs: [video, subtitles], outputs: [
            old, dir.appendingPathComponent("clip.srt"), dir.appendingPathComponent("crop.csv"),
            dir.appendingPathComponent("covers/clip_cover1.png"), dir.appendingPathComponent("cubes/clip_shot00.cube"),
        ]))
    }

    func testEveryInputIsProtected() throws {
        let out = dir.appendingPathComponent("out.mov")
        assertConflict([video], input: true, "-o or the save panel on the source")
        assertConflict([out, video], input: true, "--reframe-csv on the video")
        assertConflict([out, subtitles], input: true, "--reframe-csv on the subtitles read later")
        assertConflict([subtitles], input: true, "covers only, CSV on the subtitles")
        XCTAssertEqual(try text(video), "video")
        XCTAssertEqual(try text(subtitles), "subtitles")
        XCTAssertFalse(fm.fileExists(atPath: out.path))
    }

    func testOtherSpellingsOfAnInputAreTheInput() throws {
        let symlink = dir.appendingPathComponent("link.csv")
        try fm.createSymbolicLink(atPath: symlink.path, withDestinationPath: "clip.mp4")
        assertConflict([symlink], input: true, "symbolic link")

        let hard = dir.appendingPathComponent("hard.csv")
        try fm.linkItem(at: video, to: hard)
        assertConflict([hard], input: true, "hard link")

        let folder = dir.appendingPathComponent("folder")
        try fm.createSymbolicLink(atPath: folder.path, withDestinationPath: ".")
        assertConflict([folder.appendingPathComponent("clip.mp4")], input: true, "through a linked folder")

        assertConflict([URL(fileURLWithPath: dir.path + "/./missing/../clip.mp4")], input: true, "dots, also past a missing folder")

        let up = String(repeating: "../", count: fm.currentDirectoryPath.split(separator: "/").count)
        let real = dir.resolvingSymlinksInPath().path
        assertConflict([URL(fileURLWithPath: up + real.dropFirst() + "/clip.mp4")], input: true, "relative path")
    }

    func testLetterCaseFollowsTheVolume() throws {
        let insensitive = fm.fileExists(atPath: dir.appendingPathComponent("CLIP.MP4").path)
        try XCTSkipUnless(insensitive, "this volume tells letter case apart")
        assertConflict([dir.appendingPathComponent("CLIP.MP4")], input: true, "existing file")
        assertConflict([dir.appendingPathComponent("Out.mov"), dir.appendingPathComponent("out.MOV")], input: false, "neither exists yet")
    }

    func testOutputsMustDifferFromEachOther() throws {
        let out = dir.appendingPathComponent("out.mov")
        assertConflict([out, out], input: false, "CSV on the video about to be written")
        let link = dir.appendingPathComponent("later.csv")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "out.mov")
        assertConflict([out, link], input: false, "a link to a file that does not exist yet")
    }

    func testPassedExportReplacesTheOldOne() throws {
        let old = try file("old.mov", "old"), staged = try file(".staged.mov", "new")
        XCTAssertEqual(try OutputFiles.settle(staged, replacing: old, passed: true), old)
        XCTAssertEqual(try text(old), "new")
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
    }

    func testFailedExportIsKeptBesideTheOldOne() throws {
        let old = try file("old.mov", "old")
        let first = try OutputFiles.settle(try file(".a.mov", "failed 1"), replacing: old, passed: false)
        let second = try OutputFiles.settle(try file(".b.mov", "failed 2"), replacing: old, passed: false)
        XCTAssertEqual(first.lastPathComponent, "old_check-failed.mov")
        XCTAssertEqual(second.lastPathComponent, "old_check-failed-2.mov")
        XCTAssertEqual(try text(old), "old")
        XCTAssertEqual(try text(first), "failed 1", "an earlier failed export is not replaced either")
        XCTAssertEqual(try text(second), "failed 2")
    }

    func testAFailedReplacementSaysWhereTheNewFileIs() throws {
        let old = try file("old.mov", "old"), staged = try file(".staged.mov", "new")
        XCTAssertThrowsError(try OutputFiles.settle(staged, replacing: old, passed: true,
                                                    swap: { _, _ in throw CocoaError(.fileWriteNoPermission) })) {
            guard let e = $0 as? OutputFiles.ReplaceFailed else { return XCTFail("\($0)") }
            guard let new = e.newFile else { return XCTFail("the new file was not found: \(e)") }
            XCTAssertEqual(new.lastPathComponent, "old_not-replaced.mov", "visible, not the hidden staging name")
            XCTAssertEqual(try? text(new), "new")
            XCTAssertFalse(e.replaced)
            XCTAssertEqual(e.oldFile, old)
            XCTAssertFalse(e.outputMissing)
            XCTAssertTrue(e.description.contains(new.path))
        }
        XCTAssertEqual(try text(old), "old")
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
    }

    /// The system exchanged the two files and only then reported an error.
    func testAnErrorAfterTheSwapDoesNotCallTheOldFileNew() throws {
        let old = try file("old.mov", "old"), staged = try file(".staged.mov", "new")
        let aside = dir.appendingPathComponent("aside")
        XCTAssertThrowsError(try OutputFiles.settle(staged, replacing: old, passed: true, swap: { output, new in
            try FileManager.default.moveItem(at: output, to: aside)
            try FileManager.default.moveItem(at: new, to: output)
            try FileManager.default.moveItem(at: aside, to: new)
            throw CocoaError(.fileWriteUnknown)
        })) {
            guard let e = $0 as? OutputFiles.ReplaceFailed else { return XCTFail("\($0)") }
            XCTAssertTrue(e.replaced, "the new file is in place")
            XCTAssertFalse(e.outputMissing)
            guard let previous = e.oldFile else { return XCTFail("the old file was not found: \(e)") }
            XCTAssertEqual(previous.lastPathComponent, "old_previous.mov")
            XCTAssertEqual(try? text(previous), "old", "kept, not deleted")
            XCTAssertTrue(e.description.contains(previous.path))
        }
        XCTAssertEqual(try text(old), "new")
    }

    /// The old file was moved away, then the new one could not be put in its place.
    func testAnErrorHalfwaySaysTheTargetIsEmptyAndWhereBothFilesAre() throws {
        let old = try file("old.mov", "old"), staged = try file(".staged.mov", "new")
        let away = dir.appendingPathComponent("away.mov")
        XCTAssertThrowsError(try OutputFiles.settle(staged, replacing: old, passed: true, swap: { output, _ in
            try FileManager.default.moveItem(at: output, to: away)
            throw CocoaError(.fileWriteUnknown)
        })) {
            guard let e = $0 as? OutputFiles.ReplaceFailed else { return XCTFail("\($0)") }
            XCTAssertTrue(e.outputMissing)
            XCTAssertFalse(e.replaced)
            guard let new = e.newFile, let previous = e.oldFile else { return XCTFail("a file was not found: \(e)") }
            XCTAssertEqual(new.lastPathComponent, "old_not-replaced.mov")
            XCTAssertEqual(try? text(new), "new")
            XCTAssertEqual(previous.lastPathComponent, "away.mov")
            XCTAssertEqual(try? text(previous), "old")
            for path in [old.path, new.path, previous.path] { XCTAssertTrue(e.description.contains(path), path) }
        }
        XCTAssertFalse(fm.fileExists(atPath: old.path))
    }
}
