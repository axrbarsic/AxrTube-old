import Foundation

/// The transfer has already passed AVFoundation inspection. Record the exact
/// validated object *before* installing it. Do not search for a similar movie
/// and never trust absolute staging paths from a restored manifest.
struct OfflineVideoFinalization: Codable, Sendable {
    enum Stage: Codable, Sendable {
        case temporary(String), range(String)
    }
    struct FileWitness: Codable, Sendable, Equatable {
        let length: Int64
        let fileNumber: UInt64?
        let modified: Date?
        let first: Data
        let last: Data

        init(_ url: URL) throws {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size > 0 else { throw CocoaError(.fileReadCorruptFile) }
            length = Int64(size)
            // A same-volume rename preserves inode and mtime. In particular,
            // two videos of equal length with the same MP4 header/trailer are
            // not interchangeable; if identity changed, preserve both files.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            modified = attributes[.modificationDate] as? Date
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let n = min(64, size)
            guard let head = try file.read(upToCount: n), head.count == n else { throw CocoaError(.fileReadCorruptFile) }
            try file.seek(toOffset: UInt64(size - n))
            guard let tail = try file.read(upToCount: n), tail.count == n else { throw CocoaError(.fileReadCorruptFile) }
            first = head
            last = tail
        }
    }

    let witness: FileWitness? // nil only for a system-managed .movpkg
    let stage: Stage?

    init(source: URL, root: URL, id: String, managed: Bool) throws {
        witness = managed ? nil : try FileWitness(source)
        if managed { stage = nil; return }
        let name = source.lastPathComponent
        let parent = source.deletingLastPathComponent()
        if Self.same(parent, FileManager.default.temporaryDirectory), Self.isTemporaryName(name) {
            stage = .temporary(name)
        } else if name == "media.part", Self.validComponent(parent.lastPathComponent),
                  Self.same(parent.deletingLastPathComponent(), Self.rangeRoot(root, id)) {
            stage = .range(parent.lastPathComponent)
        } else {
            // An injected/live source can still install immediately; after a
            // restart never move an arbitrary path from disk.
            stage = nil
        }
    }

    static func same(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.resolvingSymlinksInPath().path == rhs.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func validDestinationName(_ name: String, id: String) -> Bool {
        guard validComponent(name), let decoded = (name as NSString).deletingPathExtension.removingPercentEncoding,
              decoded.hasPrefix(id + "-"), UUID(uuidString: String(decoded.dropFirst(id.count + 1))) != nil else { return false }
        let ext = (name as NSString).pathExtension
        return !ext.isEmpty && ext.count <= 12 && ext.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    func stagingURL(root: URL, id: String) -> URL? {
        let base: URL, candidate: URL
        switch stage {
        case .temporary(let name) where Self.isTemporaryName(name):
            base = FileManager.default.temporaryDirectory
            candidate = base.appendingPathComponent(name)
        case .range(let format) where Self.validComponent(format):
            base = Self.rangeRoot(root, id)
            candidate = base.appendingPathComponent(format).appendingPathComponent("media.part")
            guard Self.same(base.deletingLastPathComponent().deletingLastPathComponent(), root),
                  candidate.resolvingSymlinksInPath().pathComponents.starts(with: root.resolvingSymlinksInPath().pathComponents)
            else { return nil }
        default: return nil
        }
        guard candidate.resolvingSymlinksInPath().pathComponents.starts(with: base.resolvingSymlinksInPath().pathComponents) else { return nil }
        return candidate
    }

    func matches(_ url: URL) -> Bool {
        guard let witness else { return false }
        return (try? FileWitness(url)) == witness
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
    private static func isTemporaryName(_ name: String) -> Bool {
        guard validComponent(name) else { return false }
        let stem = (name as NSString).deletingPathExtension
        return stem.hasPrefix("axrtube-") && UUID(uuidString: String(stem.dropFirst(8))) != nil
    }
    private static func rangeRoot(_ root: URL, _ id: String) -> URL {
        let key = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return root.appendingPathComponent(".range-pieces", isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }
}
