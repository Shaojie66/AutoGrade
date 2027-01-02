import AppKit
import AutoGradeCore
import XCTest

/// The app's cover title path (CLAUDE.md 封面 / 版式), without the interface:
/// setting the title in `Project` redraws the preview with the title in it, and
/// the exported files carry the same pixels. Round 3 on the Air (2026-11-04)
/// saw no title after setting the text fields through accessibility; these
/// tests tell an app bug apart from a binding the accessibility value never reached.
@MainActor
final class CoverTitleAppTests: XCTestCase {
    let clip = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/synthetic_cover.mp4")
    var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("autograde-apptest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)   // this test's own temporary directory
    }

    /// Waits on the main actor until `condition` holds, or fails after `seconds`.
    private func wait(_ what: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { XCTFail("timed out waiting for \(what)"); throw XCTSkip("timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func bytes(_ image: NSImage?) throws -> [UInt8] {
        let cg = try XCTUnwrap(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try XCTUnwrap(cg.dataProvider?.data) as Data
        return [UInt8](data)
    }

    /// The whole state path: open, find covers, select one, type a title.
    func testSettingTheTitleRedrawsThePreviewWithIt() async throws {
        // its own settings and a memory secret store: the default ones read the real Keychain
        let suite = "autograde.covertests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TitleSuggestionSettings(defaults: defaults, secrets: TitleSuggestionAppTests.MemorySecretStore())
        let project = Project(stylesDirectory: nil, titleSettings: settings)
        project.open(clip)
        try await wait("analysis") { project.phase == .ready }
        project.findCovers()
        try await wait("covers") { project.covers != nil && project.busy == nil }
        let first = try XCTUnwrap(project.covers?.first)
        project.selectCover(first.frame)
        try await wait("plain preview") { project.coverPreview != nil }
        let plain = try bytes(project.coverPreview)

        project.coverTitleText = "漫画封面"
        try await wait("titled preview") { (try? self.bytes(project.coverPreview)) != plain }
        let titled = try bytes(project.coverPreview)
        XCTAssertEqual(titled.count, plain.count, "same size: 3:4, 1080x1440")
        let changed = stride(from: 0, to: plain.count, by: 4).filter { titled[$0..<($0 + 3)] != plain[$0..<($0 + 3)] }.count
        print("cover title in the app preview: \(changed) pixels changed")
        XCTAssertGreaterThan(changed, 1000, "the title is drawn into the preview")

        // a layout change moves it; clearing the title brings the plain cover back
        project.coverTemplate = .center
        try await wait("centre layout") { (try? self.bytes(project.coverPreview)) != titled }
        project.coverTitleText = ""
        try await wait("title cleared") { (try? self.bytes(project.coverPreview)) == plain }
    }

    /// The engine the app uses: the preview with a title is what the file holds.
    func testExportedCoverHoldsThePreviewedTitle() async throws {
        let engine = try Engine(stylesDirectory: nil)
        _ = try await engine.open(clip, style: StyleCatalog.builtinID) { _ in }
        let summary = try await engine.scanCovers { _ in }
        let c = try XCTUnwrap(summary.covers?.first)
        let title = CoverTitle(title: "漫画封面", subtitle: "第二行", template: .bottom)

        let (plainImage, _) = try await engine.coverPreview(c, aspect: .portrait3x4, title: nil)
        let (titledImage, _) = try await engine.coverPreview(c, aspect: .portrait3x4, title: title)
        let plain = try bytes(NSImage(cgImage: plainImage.value, size: .zero))
        let titled = try bytes(NSImage(cgImage: titledImage.value, size: .zero))
        XCTAssertNotEqual(plain, titled, "the title changes the preview")

        let checks = try await engine.exportCovers([(1, c)], aspects: [.portrait3x4], format: .png, title: title, to: dir) { _ in }
        XCTAssertEqual(checks.count, 1)
        XCTAssertTrue(checks[0].passed, "\(checks[0].failures)")
        let file = try XCTUnwrap(CoverWriter.readRGB(checks[0].url))
        XCTAssertEqual([file.width, file.height], [1080, 1440])
        // the file's RGB is the titled preview's BGRA, sample for sample
        var mismatched = 0, fromPlain = 0
        for i in 0..<(file.width * file.height) {
            for (c, byte) in [(0, 2), (1, 1), (2, 0)] {
                if file.rgb[i * 3 + c] != titled[i * 4 + byte] { mismatched += 1 }
                if file.rgb[i * 3 + c] != plain[i * 4 + byte] { fromPlain += 1 }
            }
        }
        XCTAssertEqual(mismatched, 0, "the exported cover is the previewed one")
        XCTAssertGreaterThan(fromPlain, 1000, "and it has the title")
    }

    // MARK: replacing an existing cover (CLAUDE.md 封面 / 写完自检)

    private let titled = CoverTitle(title: "漫画封面", subtitle: "第二行", template: .bottom)

    private func openedEngine() async throws -> (Engine, Cover.Candidate) {
        let engine = try Engine(stylesDirectory: nil)
        _ = try await engine.open(clip, style: StyleCatalog.builtinID) { _ in }
        let summary = try await engine.scanCovers { _ in }
        return (engine, try XCTUnwrap(summary.covers?.first))
    }

    /// The check passes, then the system refuses the swap: the old cover is locked, as in the Finder.
    func testACoverThatPassedButCouldNotReplaceIsNotCalledAFailedCheck() async throws {
        let (engine, c) = try await openedEngine()
        let old = try await engine.exportCovers([(1, c)], aspects: [.portrait3x4], format: .png, title: nil, to: dir) { _ in }[0].url
        let before = try Data(contentsOf: old)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: old.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: old.path) }

        let check = try await engine.exportCovers([(1, c)], aspects: [.portrait3x4], format: .png, title: titled, to: dir) { _ in }[0]
        XCTAssertFalse(check.passed)
        XCTAssertEqual(try Data(contentsOf: old), before)
        XCTAssertEqual(check.url.lastPathComponent, old.deletingPathExtension().lastPathComponent + "_not-replaced.png")
        XCTAssertNotNil(CoverWriter.readRGB(check.url))
        let copy = S.coversStopped(CoversStopped(failed: [check], reason: nil))
        print("replace failed, en: \(copy.en)\nreplace failed, zh: \(copy.zh)")
        XCTAssertFalse(copy.en.contains("failed their check"), copy.en)
        XCTAssertFalse(copy.zh.contains("自检未通过"), copy.zh)
        XCTAssertTrue(copy.en.contains("The new cover passed its check"), copy.en)
        XCTAssertTrue(copy.zh.contains("新封面已通过自检，但没能替换 \(old.path)"), copy.zh)
        for text in [copy.en, copy.zh] { XCTAssertTrue(text.contains(check.url.path), "where the new cover is") }
        XCTAssertTrue(copy.en.contains("The old file is still in place"), copy.en)
        XCTAssertTrue(copy.zh.contains("原文件还在原处"), copy.zh)
    }

    /// `image` holds the file's pixels; returns how many samples differ.
    private func differing(_ url: URL, from image: CGImage) throws -> Int {
        let file = try XCTUnwrap(CoverWriter.readRGB(url)), bgra = try bytes(NSImage(cgImage: image, size: .zero))
        XCTAssertEqual(file.width * file.height * 4, bgra.count)
        var n = 0
        for i in 0..<(file.width * file.height) {
            for (c, byte) in [(0, 2), (1, 1), (2, 0)] where file.rgb[i * 3 + c] != bgra[i * 4 + byte] { n += 1 }
        }
        return n
    }

    func testATitledCoverReplacesTheOldOneOnlyWhenItPasses() async throws {
        let (engine, c) = try await openedEngine()
        let (plainPreview, _) = try await engine.coverPreview(c, aspect: .portrait3x4, title: nil)
        let (titledPreview, _) = try await engine.coverPreview(c, aspect: .portrait3x4, title: titled)
        let old = try await engine.exportCovers([(1, c)], aspects: [.portrait3x4], format: .png, title: nil, to: dir) { _ in }[0].url
        XCTAssertEqual(try differing(old, from: plainPreview.value), 0, "the old cover has no title")
        let before = try Data(contentsOf: old)

        // the check fails: the old cover stays, the titled one is kept beside it
        let failed = try await engine.exportCovers([(1, c)], aspects: [.portrait3x4], format: .png, title: titled, to: dir, verify: Self.failing) { _ in }[0]
        XCTAssertFalse(failed.passed)
        XCTAssertNil(failed.replaceFailed)
        XCTAssertEqual(try Data(contentsOf: old), before)
        XCTAssertEqual(failed.heldBack?.lastPathComponent, old.lastPathComponent)
        XCTAssertEqual(failed.url.lastPathComponent, old.deletingPathExtension().lastPathComponent + "_check-failed.png")
        XCTAssertEqual(try differing(failed.url, from: titledPreview.value), 0, "the new cover, title included")
        XCTAssertEqual(S.coversTitle([failed]).zh, S.coversCheckFailed.zh)
        let copy = S.coversSummary(dir.path, [failed])
        for text in [copy.en, copy.zh] { XCTAssertTrue(text.contains(failed.url.path), "where the new cover is") }

        // it passes: the titled one takes the old one's place
        let passed = try await engine.exportCovers([(1, c)], aspects: [.portrait3x4], format: .png, title: titled, to: dir) { _ in }[0]
        XCTAssertTrue(passed.passed, "\(passed.failures)")
        XCTAssertEqual(passed.url.lastPathComponent, old.lastPathComponent)
        XCTAssertEqual(try differing(old, from: titledPreview.value), 0, "the titled cover is in place")
        XCTAssertGreaterThan(try differing(old, from: plainPreview.value), 1000, "and it has the title")
        XCTAssertEqual(S.coversTitle([passed]).zh, S.coversExported.zh)
    }

    /// The real check, against pixels the file does not hold.
    private nonisolated static let failing: @Sendable (URL) -> CoverCheck = { url in
        let (w, h) = CoverWriter.readRGB(url).map { ($0.width, $0.height) } ?? (1, 1)
        return CoverWriter.recheck(url, bgra: [UInt8](repeating: 1, count: w * h * 4), width: w, height: h, format: .png)
    }

    /// One export with all three results: the two kinds of failure are listed apart.
    func testFailedChecksAndFailedReplacementsAreListedApart() async throws {
        let (engine, c) = try await openedEngine()
        let aspects: [CoverAspect] = [.portrait3x4, .landscape4x3, .landscape16x9]
        let old = try await engine.exportCovers([(1, c)], aspects: aspects, format: .png, title: nil, to: dir) { _ in }.map(\.url)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: old[0].path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: old[0].path) }
        // only the 4:3 one fails its check
        let checks = try await engine.exportCovers([(1, c)], aspects: aspects, format: .png, title: titled, to: dir, verify: { url in
            guard let f = CoverWriter.readRGB(url), f.width * 3 != f.height * 4 else { return Self.failing(url) }
            var bgra = [UInt8](repeating: 255, count: f.width * f.height * 4)
            for i in 0..<(f.width * f.height) { for (c, byte) in [(0, 2), (1, 1), (2, 0)] { bgra[i * 4 + byte] = f.rgb[i * 3 + c] } }
            return CoverWriter.recheck(url, bgra: bgra, width: f.width, height: f.height, format: .png)
        }) { _ in }
        XCTAssertEqual(checks.map { $0.replaceFailed != nil }, [true, false, false])
        XCTAssertEqual(checks.map(\.passed), [false, false, true])

        XCTAssertEqual(S.coversTitle(checks).zh, S.coversCheckAndReplaceFailed.zh)
        XCTAssertEqual(S.coversTitle([checks[0], checks[2]]).zh, S.coversNotReplaced.zh)
        XCTAssertEqual(S.coversTitle([checks[1], checks[2]]).zh, S.coversCheckFailed.zh)
        let summary = S.coversSummary(dir.path, checks)
        print("both kinds, en: \(summary.en)\nboth kinds, zh: \(summary.zh)")
        for copy in [summary, S.coversStopped(CoversStopped(failed: Array(checks[0...1]), reason: "disk full"))] {
            for (text, check, replace) in [(copy.en, "These covers failed their check:", "These covers met an error while replacing the old one:"),
                                           (copy.zh, "以下封面自检未通过：", "以下封面替换旧封面时出错：")] {
                let parts = text.components(separatedBy: replace)
                XCTAssertEqual(parts.count, 2, text)
                XCTAssertTrue(parts[0].contains(check) && parts[0].contains(checks[1].url.path), text)
                XCTAssertFalse(parts[0].contains(checks[0].url.path), text)
                XCTAssertTrue(parts[1].contains(checks[0].url.path), text)
                XCTAssertFalse(parts[1].contains(checks[1].url.path), text)
                XCTAssertFalse(text.contains(checks[2].url.path), "a cover without a problem is not listed")
            }
        }
    }

    /// The swap went through, or stopped halfway: said as it is.
    func testAnErrorAroundTheSwapSaysWhereBothCoversAre() throws {
        let fm = FileManager.default, pixels = [UInt8](repeating: 100, count: 16 * 16 * 4)
        func error(_ name: String, _ swap: (URL, URL) throws -> Void) throws -> OutputFiles.ReplaceFailed {
            let old = dir.appendingPathComponent("\(name).png"), staged = dir.appendingPathComponent(".\(name).png")
            for url in [old, staged] { _ = try CoverWriter.write(bgra: pixels, width: 16, height: 16, to: url, format: .png) }
            do { _ = try OutputFiles.settle(staged, replacing: old, passed: true, swap: swap) } catch let e as OutputFiles.ReplaceFailed { return e }
            throw CocoaError(.featureUnsupported)   // it must fail
        }
        let aside = dir.appendingPathComponent("aside.png")
        let done = try error("done") { old, new in
            try fm.moveItem(at: old, to: aside)
            try fm.moveItem(at: new, to: old)
            throw CocoaError(.fileWriteUnknown)
        }
        let half = try error("half") { old, _ in
            try fm.moveItem(at: old, to: self.dir.appendingPathComponent("half-aside.png"))
            throw CocoaError(.fileWriteUnknown)
        }
        var check = try CoverWriter.write(bgra: pixels, width: 16, height: 16, to: dir.appendingPathComponent("x.png"), format: .png)
        check.replaceFailed = done
        XCTAssertEqual(S.coversTitle([check]).zh, S.coversReplacedWithError.zh)

        let doneCopy = S.coverReplaceFailed(done), halfCopy = S.coverReplaceFailed(half)
        XCTAssertTrue(doneCopy.zh.contains("新封面已通过自检，并已换到 \(done.output.path)，但替换时系统报错"), doneCopy.zh)
        XCTAssertTrue(doneCopy.en.contains("was replaced by the new file, but the system reported an error"), doneCopy.en)
        for text in [doneCopy.en, doneCopy.zh] { XCTAssertTrue(text.contains("aside.png"), text) }
        XCTAssertTrue(halfCopy.zh.contains("\(half.output.path) 现在是空的"), halfCopy.zh)
        XCTAssertTrue(halfCopy.en.contains("nothing is at \(half.output.path) now"), halfCopy.en)
        for text in [halfCopy.en, halfCopy.zh] {
            XCTAssertTrue(text.contains("half-aside.png") && text.contains("half_not-replaced.png"), text)
        }
        for copy in [doneCopy, halfCopy] {
            XCTAssertFalse(copy.en.contains("still in place") || copy.zh.contains("还在原处"), "the old cover is elsewhere")
        }
    }
}
