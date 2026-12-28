import Foundation

/// Keeps what is written off the files it is made from (CLAUDE.md 导出 / 不覆盖来源).
public enum OutputFiles {
    /// Two paths that lead to one file. Nothing has been written when this is thrown.
    public struct Conflict: Error, CustomStringConvertible {
        public let output: URL
        public let other: URL
        public let otherIsInput: Bool

        public var description: String {
            otherIsInput
                ? "\(output.path) is the input file \(other.path); nothing was written, choose another output"
                : "\(output.path) and \(other.path) are the same output file; nothing was written, choose different names"
        }
    }

    /// The check passed, but the system reported an error while putting the new file in the
    /// old one's place. It may have done all, part or none of it; both files were looked for
    /// afterwards by identity, and neither was deleted.
    public struct ReplaceFailed: Error, CustomStringConvertible {
        public let output: URL
        public let staged: URL         // where the new file was before
        public let newFile: URL?       // where each is now; nil: not found
        public let oldFile: URL?
        public let outputMissing: Bool // nothing is at `output` now
        public let reason: String

        /// The new file is in place despite the error.
        public var replaced: Bool { newFile == output }
        /// Where to look when one of the two was not found.
        public var lookAt: [URL] { [output, replaced ? staged : newFile ?? staged] }

        public var description: String {
            var parts = [replaced ? "\(output.path) was replaced by the new file, but the system reported an error (\(reason))"
                                  : "\(output.path) could not be replaced (\(reason))"]
            if let newFile, !replaced { parts.append("the new file is \(newFile.path)") }
            if let oldFile, oldFile != output { parts.append("the old file is \(oldFile.path)") }
            if outputMissing { parts.append("nothing is at \(output.path) now") }
            if newFile == nil || oldFile == nil {
                let lost = newFile == nil ? (oldFile == nil ? "the new and the old file" : "the new file") : "the old file"
                parts.append("could not find \(lost); look at " + lookAt.map(\.path).joined(separator: " and "))
            }
            return parts.joined(separator: "; ")
        }
    }

    /// Call with every input and every file about to be written, before the first write.
    /// Compares files, not spellings: links, letter case and relative paths are followed.
    public static func checkDistinct(inputs: [URL], outputs: [URL]) throws {
        let sources = Dictionary(inputs.map { (FileIdentity($0), $0) }, uniquingKeysWith: { first, _ in first })
        var seen: [FileIdentity: URL] = [:]
        for url in outputs {
            let id = FileIdentity(url)
            if let input = sources[id] { throw Conflict(output: url, other: input, otherIsInput: true) }
            if let earlier = seen.updateValue(url, forKey: id) { throw Conflict(output: url, other: earlier, otherIsInput: false) }
        }
    }

    /// A hidden name beside `output` for a file that must pass its check before it takes that place.
    static func staging(for output: URL) -> URL {
        output.deletingLastPathComponent().appendingPathComponent(".autograde-\(UUID().uuidString)")
            .appendingPathExtension(output.pathExtension)
    }

    /// Finish an export that was written to `staged`, beside the existing `output`.
    /// Passed: swap it in. Failed: leave `output` alone and keep the new file next to
    /// it as `<name>_check-failed.<ext>`. Returns where the new file is. When the swap
    /// itself fails, `ReplaceFailed` says where both files are; one left under the hidden
    /// name becomes `<name>_not-replaced.<ext>` (the new file) or `<name>_previous.<ext>` (the old).
    /// `swap` is replaceable so that tests can make it fail.
    public static func settle(_ staged: URL, replacing output: URL, passed: Bool,
                              swap: (_ old: URL, _ new: URL) throws -> Void = {
                                  _ = try FileManager.default.replaceItemAt($0, withItemAt: $1)
                              }) throws -> URL {
        guard passed else { return keep(staged, beside: output, as: "check-failed") }
        let new = FileIdentity(staged), old = FileIdentity(output)
        do {
            try swap(output, staged)
            return output
        } catch {
            // the swap may have moved either file before it failed: go by identity, not by name
            let fm = FileManager.default
            let named = (error as NSError).userInfo.values.compactMap { $0 as? URL }
            let beside = (try? fm.contentsOfDirectory(at: output.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
            func find(_ id: FileIdentity) -> URL? {
                id.exists ? ([output, staged] + named + beside).first { FileIdentity($0) == id } : nil
            }
            var newFile = find(new), oldFile = find(old)
            if newFile == staged { newFile = keep(staged, beside: output, as: "not-replaced") }
            else if oldFile == staged { oldFile = keep(staged, beside: output, as: "previous") }
            throw ReplaceFailed(output: output, staged: staged, newFile: newFile, oldFile: oldFile,
                                outputMissing: !fm.fileExists(atPath: output.path), reason: "\(error)")
        }
    }

    /// Give a staged (hidden) file a visible name of its own; it stays where it is if that is impossible.
    private static func keep(_ staged: URL, beside output: URL, as suffix: String) -> URL {
        let fm = FileManager.default
        let stem = output.deletingPathExtension().lastPathComponent
        for n in 1...100 {
            let name = "\(stem)_\(suffix)" + (n == 1 ? "" : "-\(n)")
            let kept = output.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(output.pathExtension)
            if (try? fm.moveItem(at: staged, to: kept)) != nil { return kept }   // refuses a name already taken
        }
        return staged
    }
}

/// Which file a path leads to: device and inode when it exists; otherwise those of the
/// nearest existing folder and the names still missing below it.
struct FileIdentity: Hashable {
    private let device: dev_t
    private let inode: ino_t
    private let missing: [String]
    var exists: Bool { missing.isEmpty }

    init(_ url: URL) {
        var path = Self.resolve(url.absoluteURL.path), names: [String] = [], info = stat()
        while stat(path, &info) != 0, path != "/" {
            names.insert((path as NSString).lastPathComponent, at: 0)
            path = (path as NSString).deletingLastPathComponent
        }
        // a name that does not exist yet has no inode: compare it the way its volume will
        let caseSensitive = pathconf(path, _PC_CASE_SENSITIVE) == 1
        device = info.st_dev
        inode = info.st_ino
        missing = caseSensitive ? names : names.map { $0.folding(options: .caseInsensitive, locale: nil) }
    }

    /// `path` without links, "." or "..", also where it does not exist yet (a link to a
    /// missing file still says where a write would go).
    private static func resolve(_ path: String) -> String {
        func parts(_ s: String) -> [String] { s.split(separator: "/").reversed().map(String.init) }
        var pending = parts(path), current = "", links = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                current = current.lastIndex(of: "/").map { String(current[..<$0]) } ?? ""
                continue
            }
            let next = current + "/" + part
            if links < 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                links += 1
                if target.hasPrefix("/") { current = "" }
                pending += parts(target)
            } else {
                current = next
            }
        }
        return current.isEmpty ? "/" : current
    }
}
