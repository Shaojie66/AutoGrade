import AutoGradeCore
import CoreML
import Foundation

let usage = """
usage: autograde <input> -o <output.mov> [--style fivek] [--cube-dir DIR] [--cut 0.25] [--size 65] [--codec hevc|prores] [--no-audio] [--reframe 9:16|16:9]
                 [--subtitles srt|burn|both] [--subtitle-lang zh-CN] [--subtitle-file in.srt]
                 [--denoise 0.5] [--background blur|white|black|green|#RRGGBB] [--background-strength 0.6]
                 [--covers DIR] [--cover-aspects 3:4,16:9] [--cover-count 3] [--cover-format png|jpeg] [--cover-overwrite]
                 [--cover-title TEXT] [--cover-subtitle TEXT] [--cover-template bottom|corner|center]
       autograde <input> --covers DIR [...]          covers only, no video
       autograde <input> --cover-suggest-titles [--cover-topic TEXT] [--subtitle-file in.srt] [--cover-exclude "a;b"]
       autograde --list-styles
       autograde --list-languages
       autograde --download-speech-model zh-CN

  Grades every shot of <input> with AdaInt and writes <output.mov>.
  --style      style id (default fivek, the built-in FiveK sRGB weights); others are
               installed by Tools/install-style.sh, see --list-styles
  --list-styles  print the installed styles and exit
  --cube-dir   also write one .cube per shot into DIR
  --cut        shot-cut threshold, colour-histogram L1 distance (default 0.25)
  --size       shot LUT lattice size (default 65)
  --codec      output codec (default hevc)
  --no-audio   do not copy the source's audio track (copied as it is by default)
  --reframe    crop to 9:16 (1080x1920) or 16:9 (1920x1080), following the subject
  --subtitles  srt: write <output>.srt; burn: draw them into the picture; both (macOS 26+ to recognise)
  --subtitle-lang  recognition language (default zh-CN); see --list-languages
  --subtitle-file  use this SRT instead of recognising speech
  --download-speech-model LANG  download that language's system speech model (network; needed once)
  --denoise S  temporal noise reduction, strength 0-1 (macOS 26+)
  --background behind people: blur, or a flat colour (white, black, green, #RRGGBB)
  --background-strength S  blur strength 0-1 (default 0.6; sigma = 3% of the height at 1)
  --covers DIR  write cover stills: each shot's best frame (sharpness, exposure, faces, motion), the top
               --cover-count (default 3), graded like the video, in each of --cover-aspects
               (3:4 1080x1440, 4:3 1440x1080, 16:9 1920x1080, orig; default 3:4,16:9); PNG unless
               --cover-format jpeg. Existing files are an error unless --cover-overwrite, which replaces
               them only with covers that pass their check.
  --cover-title TEXT  draw this title on every cover (white, black outline), kept clear of the face when it can be;
               --cover-subtitle adds a smaller second line; --cover-template bottom (default), corner or center
  --cover-suggest-titles  print 5 title candidates from DeepSeek and exit (nothing is analysed or written).
               Sends text only: --cover-topic and the subtitles (--subtitle-file, else <input>.srt beside the video,
               first 2000 characters). Needs DEEPSEEK_API_KEY in the environment. --cover-exclude lists titles
               already offered, for another batch. Pick one and run again with --cover-title.
  --reframe-csv FILE  also write each frame's crop and subject (frame, seconds, shot, mode, centre, origin,
               length, subject source / x / y)
  Input must be 8-bit 4:2:0 BT.709, limited or full range. After writing, the output is checked
  (timestamps, BT.709 tags, audio, sampled frames); a failed check exits with status 1
  and keeps the file.
"""

struct Options {
    var input: URL
    var output: URL?              // nil: covers only
    var cubeDir: URL?
    var cut = ShotDetector.defaultThreshold
    var size = 65
    var codec = OutputCodec.hevc
    var style = StyleCatalog.builtinID
    var audio = true
    var reframe: Aspect?
    var reframeCSV: URL?
    var subtitles: String?        // srt | burn | both
    var subtitleLang = "zh-CN"
    var subtitleFile: URL?
    var enhance = EnhanceSettings()
    var covers: CoverOptions?
    var suggest: SuggestOptions?
}

struct SuggestOptions {
    var topic: String?
    var exclude: [String] = []
    var aspects: [CoverAspect]      // the covers the title is for: sets the length limit
}

struct CoverOptions {
    var directory: URL
    var aspects = Cover.defaultAspects
    var count = Cover.defaultCount
    var format = CoverFormat.png
    var overwrite = false
    var title: CoverTitle?
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("autograde: \(message)\n".utf8))
    exit(1)
}

func convert<T>(_ text: String, _ make: (String) -> T?, _ message: String) -> T {
    guard let v = make(text) else { fail(message) }
    return v
}

func parse(_ args: [String]) -> Options {
    var input: URL?, output: URL?, cubeDir: URL?
    var cut = ShotDetector.defaultThreshold, size = 65, codec = OutputCodec.hevc, style = StyleCatalog.builtinID
    var audio = true
    var reframe: Aspect?
    var reframeCSV: URL?
    var subtitles: String?, subtitleLang = "zh-CN", subtitleFile: URL?
    var denoise: Float?, background: String?, backgroundStrength = BackgroundEffect.defaultBlurStrength
    var coverDir: URL?, coverAspects = Cover.defaultAspects, coverCount = Cover.defaultCount, coverFormat = CoverFormat.png
    var coverOverwrite = false
    var coverTitle: String?, coverSubtitle: String?, coverTemplate = CoverTitleTemplate.bottom
    var suggestTitles = false, coverTopic: String?, coverExclude: [String] = []
    var it = args.makeIterator()
    func value(_ flag: String) -> String {
        guard let v = it.next() else { fail("\(flag) needs a value\n\n\(usage)") }
        return v
    }
    while let arg = it.next() {
        switch arg {
        case "-o", "--output": output = URL(fileURLWithPath: value(arg))
        case "--cube-dir": cubeDir = URL(fileURLWithPath: value(arg), isDirectory: true)
        case "--cut": cut = convert(value(arg), Float.init, "--cut wants a number")
        case "--size": size = convert(value(arg), Int.init, "--size wants an integer")
        case "--codec": codec = convert(value(arg), OutputCodec.init(rawValue:), "--codec is hevc or prores")
        case "--style": style = value(arg)
        case "--no-audio": audio = false
        case "--reframe": reframe = convert(value(arg), Aspect.init(rawValue:), "--reframe is 9:16 or 16:9")
        case "--reframe-csv": reframeCSV = URL(fileURLWithPath: value(arg))
        case "--subtitles":
            let v = value(arg)
            guard ["srt", "burn", "both"].contains(v) else { fail("--subtitles is srt, burn or both") }
            subtitles = v
        case "--subtitle-lang": subtitleLang = value(arg)
        case "--subtitle-file": subtitleFile = URL(fileURLWithPath: value(arg))
        case "--denoise":
            let v = convert(value(arg), Float.init, "--denoise wants a strength 0-1")
            guard (0...1).contains(v) else { fail("--denoise wants a strength 0-1") }
            denoise = v
        case "--background": background = value(arg)
        case "--background-strength":
            let v = convert(value(arg), Float.init, "--background-strength wants 0-1")
            guard (0...1).contains(v) else { fail("--background-strength wants 0-1") }
            backgroundStrength = v
        case "--covers": coverDir = URL(fileURLWithPath: value(arg), isDirectory: true)
        case "--cover-aspects":
            coverAspects = value(arg).split(separator: ",").map {
                convert(String($0), CoverAspect.init(rawValue:), "--cover-aspects lists 3:4, 4:3, 16:9, orig")
            }
            if coverAspects.isEmpty { fail("--cover-aspects lists 3:4, 4:3, 16:9, orig") }
        case "--cover-count":
            coverCount = convert(value(arg), Int.init, "--cover-count wants an integer")
            guard coverCount >= 1 else { fail("--cover-count must be at least 1") }
        case "--cover-format": coverFormat = convert(value(arg), CoverFormat.init(rawValue:), "--cover-format is png or jpeg")
        case "--cover-overwrite": coverOverwrite = true
        case "--cover-suggest-titles": suggestTitles = true
        case "--cover-topic": coverTopic = value(arg)
        case "--cover-exclude":
            coverExclude = value(arg).split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case "--cover-title": coverTitle = value(arg)
        case "--cover-subtitle": coverSubtitle = value(arg)
        case "--cover-template":
            coverTemplate = convert(value(arg), CoverTitleTemplate.init(rawValue:), "--cover-template is bottom, corner or center")
        case "--list-languages": listLanguages(); exit(0)
        case "--download-speech-model": downloadModel(value(arg)); exit(0)
        case "--list-styles": listStyles(); exit(0)
        case "-h", "--help": print(usage); exit(0)
        default:
            if arg.hasPrefix("-") || input != nil { fail("unexpected argument \(arg)\n\n\(usage)") }
            input = URL(fileURLWithPath: arg)
        }
    }
    guard let input, output != nil || coverDir != nil || suggestTitles else { fail(usage) }
    if suggestTitles && output != nil { fail("--cover-suggest-titles only prints candidates; pick one, then run again with --cover-title") }
    if !suggestTitles && (coverTopic != nil || !coverExclude.isEmpty) { fail("--cover-topic and --cover-exclude go with --cover-suggest-titles") }
    if output == nil && subtitles != nil { fail("--subtitles needs -o (covers have no subtitles)") }
    if coverDir == nil && !suggestTitles && (coverTitle != nil || coverSubtitle != nil) { fail("--cover-title needs --covers") }
    if coverSubtitle != nil && coverTitle == nil { fail("--cover-subtitle needs --cover-title") }
    guard (2...129).contains(size) else { fail("--size must be in 2...129") }
    if denoise != nil && !EnhanceSettings.denoiseAvailable { fail("--denoise needs macOS 26 or later") }
    let effect: BackgroundEffect? = background.map {
        guard let e = BackgroundEffect(name: $0, strength: backgroundStrength) else {
            fail("--background is blur, white, black, green or #RRGGBB")
        }
        return e
    }
    return Options(input: input, output: output, cubeDir: cubeDir, cut: cut, size: size, codec: codec, style: style, audio: audio, reframe: reframe,
                   reframeCSV: reframeCSV, subtitles: subtitles, subtitleLang: subtitleLang, subtitleFile: subtitleFile,
                   enhance: EnhanceSettings(denoise: denoise, background: effect),
                   covers: coverDir.map { CoverOptions(directory: $0, aspects: coverAspects, count: coverCount, format: coverFormat,
                                                       overwrite: coverOverwrite,
                                                       title: coverTitle.map { CoverTitle(title: $0, subtitle: coverSubtitle, template: coverTemplate) }) },
                   suggest: suggestTitles ? SuggestOptions(topic: coverTopic, exclude: coverExclude, aspects: coverAspects) : nil)
}

func listLanguages() {
    guard #available(macOS 26.0, *) else { fail("speech recognition needs macOS 26 or later") }
    do {
        for id in try Transcriber.supportedLanguages() {
            let state = try Transcriber.locale(for: id).map { try Transcriber.modelState($0).rawValue } ?? "unsupported"
            print("  \(id.padding(toLength: 8, withPad: " ", startingAt: 0)) \(state)")
        }
    } catch {
        fail("\(error)")
    }
}

func downloadModel(_ identifier: String) {
    guard #available(macOS 26.0, *) else { fail("speech recognition needs macOS 26 or later") }
    do {
        guard let locale = try Transcriber.locale(for: identifier) else { fail("\(identifier) is not supported; see --list-languages") }
        let before = try Transcriber.modelState(locale)
        print("\(locale.identifier): \(before.rawValue)")
        guard before == .needsDownload else { return }
        try Transcriber.downloadModel(locale) { p in print(String(format: "  downloading %.0f%%", p * 100)) }
        print("\(locale.identifier): \(try Transcriber.modelState(locale).rawValue)")
    } catch {
        fail("\(error)")
    }
}

func listStyles() {
    do {
        let catalog = try StyleCatalog(kernels: GradeKernels(metal: try MetalContext()), directory: StyleCatalog.defaultDirectory)
        for warning in catalog.warnings { print("warning: \(warning)") }
        print("styles in \(StyleCatalog.defaultDirectory.path):")
        for s in catalog.styles {
            print("  \(s.id.padding(toLength: 18, withPad: " ", startingAt: 0))\(s.nameEN) / \(s.nameZH)\(s.isBuiltin ? " (built in)" : "")")
        }
    } catch {
        fail("\(error)")
    }
}

func ms(_ seconds: Double, _ frames: Int) -> String { String(format: "%6.2f ms/frame", seconds * 1000 / Double(max(frames, 1))) }

let options = parse(Array(CommandLine.arguments.dropFirst()))

/// --cover-suggest-titles (CLAUDE.md 封面 / 云端候选): text only, the key from the environment only.
func suggestTitles(_ o: Options, _ s: SuggestOptions) async {
    guard let key = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"], !key.isEmpty else {
        fail("--cover-suggest-titles needs DEEPSEEK_API_KEY in the environment; nothing was sent")
    }
    let srt = o.subtitleFile ?? o.input.deletingPathExtension().appendingPathExtension("srt")
    var cues: [SubtitleCue] = []
    if FileManager.default.fileExists(atPath: srt.path) {
        do {
            let parsed = Subtitles.parseSRT(try String(contentsOf: srt, encoding: .utf8))
            for w in parsed.warnings { print("warning: \(srt.lastPathComponent): \(w)") }
            cues = parsed.cues
        } catch {
            fail("could not read \(srt.path): \(error)")
        }
    } else if o.subtitleFile != nil {
        fail("\(srt.path) does not exist")
    }
    let size: (Int, Int)
    do {
        let info = try VideoReader(url: o.input, device: try MetalContext().device).info
        size = (info.width, info.height)
    } catch {
        fail("\(error)")
    }
    let request = TitleRequest(topic: s.topic, cues: cues, aspects: s.aspects, sourceWidth: size.0, sourceHeight: size.1, exclude: s.exclude)
    if request.isEmpty { fail("nothing to base titles on: give --cover-topic, or subtitles (--subtitle-file or \(srt.lastPathComponent))") }
    let subtitleChars = request.transcript?.count ?? 0
    print("suggest: sending to DeepSeek (\(TitleSuggester.model)) text only — topic \(request.topic?.count ?? 0) chars, "
          + "subtitles \(min(subtitleChars, TitleSuggester.transcriptLimit)) of \(subtitleChars) chars"
          + (cues.isEmpty ? "" : " from \(srt.lastPathComponent)") + (s.exclude.isEmpty ? "" : ", \(s.exclude.count) already offered")
          + "; up to \(request.limit) characters each")
    if request.isThin { print("note: only a topic — the candidates will be close to each other; subtitles or a longer description help") }
    let start = Date()
    do {
        let titles = try await TitleSuggester.suggest(request, key: key)
        print(String(format: "suggest: %d candidates in %.2f s (check the facts before using one):", titles.count, Date().timeIntervalSince(start)))
        for (i, t) in titles.enumerated() { print("  \(i + 1). \(t)") }
        print("pick one: --covers DIR --cover-title \"<title>\"; another batch: add --cover-exclude \"\(titles.joined(separator: ";"))\"")
    } catch {
        fail("\(error)")
    }
}

if let s = options.suggest {
    await suggestTitles(options, s)
    exit(0)
}
do {
    // No write may land on an input or on another output (CLAUDE.md 导出): the names known now are
    // checked before the long work, all of them again before the first write.
    let inputs = [options.input] + [options.subtitleFile].compactMap { $0 }
    let csvURL = options.reframe == nil ? nil : options.reframeCSV
    let srtURL = options.subtitles == nil || options.subtitles == "burn"
        ? nil : options.output?.deletingPathExtension().appendingPathExtension("srt")
    let named = [options.output, csvURL, srtURL].compactMap { $0 }
    try OutputFiles.checkDistinct(inputs: inputs, outputs: named)
    let engine = try AutoGrader()
    print("autograde \(AutoGrade.version) — \(engine.metal.device.name)")
    for warning in engine.catalog.warnings { print("warning: \(warning)") }
    guard let style = engine.catalog.style(options.style) else {
        fail("no style \"\(options.style)\" is installed; see --list-styles")
    }
    let analysis = try engine.analyze(options.input, lutSize: options.size, cutThreshold: options.cut, style: style.id)
    let info = analysis.info
    for warning in analysis.warnings { print("warning: \(warning)") }
    print("\(options.input.lastPathComponent): \(info.width)x\(info.height), \(analysis.frameCount) frames, "
          + "\(analysis.shots.count) shots, LUT \(options.size)^3, cut \(options.cut), style \(style.id) (\(style.nameEN))")
    for (k, shot) in analysis.shots.enumerated() { print(String(format: "  shot %02d: frames %d-%d", k, shot.first, shot.last)) }
    let a = analysis.times
    print("analyze: decode \(ms(a.decode, a.frames)), yuv→rgb \(ms(a.convert, a.frames)), resize \(ms(a.resize, a.frames)), "
          + "predict \(ms(a.predict, a.frames)), bake \(ms(a.bake, a.frames)), detect+avg \(ms(a.detect, a.frames))")
    var path: CropPath?, subjects: SubjectTrack?
    var csvText: String?, srtText: String?       // written once every output is known
    if let aspect = options.reframe {
        let track = try engine.detectSubjects(options.input, analysis: analysis)
        subjects = track
        let p = Reframe.path(track: track, shots: analysis.shots, frameTimes: analysis.frameTimes, width: info.width,
                             height: info.height, aspect: aspect, overrides: Array(repeating: nil, count: analysis.shots.count))
        print(String(format: "reframe %@: crop %.1fx%.1f -> %dx%d; subject: %d faces, %d people, %d saliency, %d none; %@ (%.2f s)",
                     aspect.rawValue, p.length.x, p.length.y, p.outputSize.width, p.outputSize.height,
                     track.count(.face), track.count(.human), track.count(.saliency),
                     track.samples.filter { $0 == nil }.count, ms(track.seconds, analysis.frameCount), track.seconds))
        for (k, mode) in p.modes.enumerated() {
            let shot = analysis.shots[k], c = p.centers[shot.first...shot.last]
            print(String(format: "  shot %02d: %@, centre %.3f-%.3f", k, mode.rawValue, c.min()!, c.max()!))
        }
        path = p
        if csvURL != nil {
            var text = "frame,seconds,shot,mode,centre,origin_x,origin_y,length_x,length_y,subject,subject_x,subject_y\n"
            for f in 0..<analysis.frameCount {
                let k = analysis.shotIndex(forFrame: f), o = p.origins[f], s = track.samples[f]
                text += String(format: "%d,%.6f,%d,%@,%.6f,%.3f,%.3f,%.3f,%.3f,%@,%.4f,%.4f\n", f, analysis.frameTimes[f].seconds, k,
                               p.modes[k].rawValue, p.centers[f], o.x, o.y, p.length.x, p.length.y,
                               s?.source.rawValue ?? "none", s?.center.x ?? -1, s?.center.y ?? -1)
            }
            csvText = text
        }
    }
    // subtitles (CLAUDE.md 字幕): an SRT given, or recognised on this Mac
    var cues: [SubtitleCue]?
    if options.subtitles != nil {
        if let file = options.subtitleFile {
            let parsed = Subtitles.parseSRT(try String(contentsOf: file, encoding: .utf8))
            for w in parsed.warnings { print("warning: \(file.lastPathComponent): \(w)") }
            cues = parsed.cues
            print("subtitles: \(parsed.cues.count) cues from \(file.lastPathComponent)")
        } else {
            guard #available(macOS 26.0, *) else { fail("recognising speech needs macOS 26 or later; use --subtitle-file") }
            guard let locale = try Transcriber.locale(for: options.subtitleLang) else {
                fail("\(options.subtitleLang) is not supported; see --list-languages")
            }
            let start = CFAbsoluteTimeGetCurrent()
            let tokens: [SubtitleToken]
            do {
                tokens = try Transcriber.transcribe(options.input, locale: locale)
            } catch {
                fail("speech recognition failed (\(error)); if the model is missing: autograde --download-speech-model \(options.subtitleLang)")
            }
            let frameSeconds = info.duration.seconds / Double(max(analysis.frameCount, 1))
            let made = Subtitles.cues(tokens: tokens, cuts: analysis.shots.dropFirst().map { analysis.frameTimes[$0.first].seconds },
                                      frameSeconds: frameSeconds, script: SubtitleScript(language: locale.identifier),
                                      vertical: options.reframe == .vertical9x16)
            cues = made
            print(String(format: "subtitles: %@, %d tokens -> %d cues in %.2f s", locale.identifier, tokens.count, made.count,
                         CFAbsoluteTimeGetCurrent() - start))
        }
        if let srt = srtURL, let cues {
            if FileManager.default.fileExists(atPath: srt.path) { fail("\(srt.path) already exists (refusing to overwrite)") }
            srtText = Subtitles.srt(cues)
        }
    }
    let outSize = path?.outputSize ?? (info.width, info.height)
    let burn = (options.subtitles == "burn" || options.subtitles == "both") ? cues.map {
        SubtitleBurn(cues: $0, width: outSize.0, height: outSize.1, kernels: engine.kernels)
    } : nil
    var enhance = options.enhance
    if enhance.background != nil {
        let start = Date()
        let coverage = try engine.personCoverage(options.input, analysis: analysis)
        let people = PersonSegmentation.shotsWithPeople(coverage: coverage, shots: analysis.shots)
        enhance.backgroundShots = people
        let skipped = people.indices.filter { !people[$0] }.map { String($0 + 1) }
        print(String(format: "people:  %.2f s, %d of %d shots", Date().timeIntervalSince(start), people.count - skipped.count, people.count)
              + (skipped.isEmpty ? "" : "; no one found in shot \(skipped.joined(separator: ", ")), background left as it is"))
    }
    // covers (CLAUDE.md 封面): scan and name them before the long export, so an existing file fails early
    var coverPlan: [(rank: Int, candidate: Cover.Candidate, aspect: CoverAspect, url: URL)] = []
    if let c = options.covers {
        let scan = try engine.coverScan(options.input, analysis: analysis, track: subjects)
        let scores = Cover.scores(scan.features, faces: scan.track.samples, shots: analysis.shots, frameTimes: analysis.frameTimes)
        let picks = Cover.candidates(scores, shots: analysis.shots, frameTimes: analysis.frameTimes)
        print(String(format: "covers:  scan %@ (%.2f s)%@, %d candidates", ms(scan.seconds, analysis.frameCount), scan.seconds,
                     subjects == nil ? " with subject detection" : "", picks.count))
        let prefix = options.input.deletingPathExtension().lastPathComponent
        for (r, pick) in picks.prefix(c.count).enumerated() {
            for aspect in c.aspects {
                let name = Cover.fileName(prefix: prefix, rank: r + 1, shot: pick.shot, frame: pick.frame, aspect: aspect, format: c.format)
                coverPlan.append((r + 1, pick, aspect, c.directory.appendingPathComponent(name)))
            }
        }
        if !c.overwrite, let existing = coverPlan.first(where: { FileManager.default.fileExists(atPath: $0.url.path) }) {
            fail("\(existing.url.path) already exists (refusing to overwrite; --cover-overwrite replaces covers)")
        }
        subjects = scan.track
    }
    let cubePrefix = options.input.deletingPathExtension().lastPathComponent
    let cubeURLs = options.cubeDir.map { dir in
        analysis.shots.indices.map { dir.appendingPathComponent(AutoGrader.cubeName(prefix: cubePrefix, shot: $0)) }
    } ?? []
    try OutputFiles.checkDistinct(inputs: inputs, outputs: named + coverPlan.map(\.url) + cubeURLs)
    // the first writes
    if let csvURL, let csvText { try csvText.write(to: csvURL, atomically: true, encoding: .utf8) }
    if let srtURL, let srtText {
        try srtText.write(to: srtURL, atomically: true, encoding: .utf8)
        print("wrote \(srtURL.path)")
    }
    var passed = true
    if let output = options.output {
        let result = try engine.render(options.input, analysis: analysis, luts: analysis.luts, to: output,
                                       codec: options.codec, audio: options.audio, reframe: path, subtitles: burn,
                                       enhance: enhance.isEmpty ? nil : enhance)
        let r = result.times
        if let e = result.enhance {
            print("enhance: " + [e.denoise.map { String(format: "denoise %.2f", $0) }, e.background.map { "background \($0)" }]
                .compactMap { $0 }.joined(separator: ", "))
        }
        for warning in result.warnings { print("warning: \(warning)") }
        print("render:  decode \(ms(r.decode, r.frames)), yuv→rgb \(ms(r.convert, r.frames)), apply+bgra \(ms(r.apply, r.frames)), "
              + "encode \(ms(r.encode, r.frames))")
        print("wrote \(output.path)" + (result.audioPackets.map { " (audio: \($0) packets copied)" } ?? " (no audio)"))
        let report = try engine.checkExport(output, source: options.input, analysis: analysis, luts: analysis.luts,
                                            render: result)
        for f in report.frames {
            print(String(format: "check:   shot %02d frame %d: mean %.2f, bias R %+.2f G %+.2f B %+.2f levels",
                         f.shot, f.frame, f.meanAbs, f.bias[0], f.bias[1], f.bias[2]))
        }
        if let d = report.audioMaxDiff, let f = report.audioFrames {
            print(String(format: "check:   audio decoded: max diff %.2e, %d frames vs source %d", d, f.export, f.source))
        }
        print(String(format: "check:   %d video samples, %@, %.2f s — %@", report.videoSamples,
                     report.audioPackets.map { "\($0) audio packets" } ?? "no audio", report.seconds,
                     report.passed ? "passed" : "FAILED"))
        if !report.subtitleBands.isEmpty {
            print("check:   subtitle band, share far off: " + report.subtitleBands.map { String(format: "%.4f", $0) }.joined(separator: " "))
        }
        for failure in report.failures { print("check failed: \(failure)") }
        passed = passed && report.passed
    }
    if let c = options.covers, !coverPlan.isEmpty {
        try FileManager.default.createDirectory(at: c.directory, withIntermediateDirectories: true)
        let enhancer = try enhance.isEmpty ? nil : Enhancer(settings: enhance, width: info.width, height: info.height, kernels: engine.kernels)
        var targets: [CoverAspect: CoverTargets] = [:]
        var frames: [Int: EnhancedFrame] = [:]
        let track = subjects ?? SubjectTrack(samples: Array(repeating: nil, count: analysis.frameCount))
        for item in coverPlan {
            let pick = item.candidate, shot = analysis.shots[pick.shot]
            let frame = try frames[pick.frame] ?? engine.decodeFrame(options.input, analysis: analysis, index: pick.frame,
                                                                       enhancer: enhancer, exact: true)
            frames[pick.frame] = frame
            let t = try targets[item.aspect] ?? CoverTargets(kernels: engine.kernels, sourceWidth: info.width,
                                                             sourceHeight: info.height, aspect: item.aspect)
            targets[item.aspect] = t
            let centre = Cover.center(frame: pick.frame, track: track, shot: shot)
            let (w, h) = item.aspect.outputSize(sourceWidth: info.width, sourceHeight: info.height)
            let title = try c.title.flatMap {
                try engine.coverTitleOverlay($0, aspect: item.aspect, sourceWidth: info.width, sourceHeight: info.height,
                                             center: centre, face: track.samples[pick.frame])
            }
            if title?.overlapsFace == true { print("warning: cover \(item.rank) \(item.aspect.rawValue): the title overlaps the face") }
            let bgra = try engine.renderCover(frame, lut: analysis.luts[pick.shot], aspect: item.aspect, center: centre, into: t,
                                              title: title?.overlay)
            let check = try CoverWriter.write(bgra: bgra, width: w, height: h, to: item.url, format: c.format, overwrite: c.overwrite)
            print(String(format: "cover %d: shot %02d frame %d (pick %.3f, rank %.3f, centre %.2f,%.2f) %@ %dx%d -> %@ — %@",
                         item.rank, pick.shot, pick.frame, pick.pick, pick.rank, centre.x, centre.y, item.aspect.rawValue, w, h,
                         check.url.lastPathComponent,
                         check.passed ? (c.format == .png ? "check passed" : String(format: "check passed, mean %.2f", check.meanAbs))
                                      : check.replaceFailed == nil ? "CHECK FAILED" : "check passed, ERROR WHILE REPLACING"))
            if let e = check.replaceFailed {
                print("cover replace error: the new cover passed its check; \(e)" + (e.oldFile == e.output ? "; the old file is still in place" : ""))
            } else if !check.passed {
                for failure in check.failures { print("cover check failed: \(failure)") }
                print("cover kept at \(check.url.path)" + (check.heldBack.map { "; \($0.path) was not replaced" } ?? ""))
            }
            passed = passed && check.passed
        }
    }
    if let dir = options.cubeDir {
        let cubes = try engine.writeCubes(analysis, luts: analysis.luts, to: dir, prefix: cubePrefix)
        print("wrote \(cubes.count) .cube to \(dir.path)")
    }
    if !passed { exit(1) }
} catch {
    fail("\(error)")
}
