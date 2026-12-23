import AVFoundation
import Foundation

/// Переносит загрузки прежней версии (`Documents/SmartTubeDownloads`) в библиотеку.
///
/// Порядок для каждого ролика: копия, проверка, запись в библиотеке и только потом
/// удаление старого файла. Прерванный перенос продолжается при следующем запуске,
/// а то, что перенести не удалось, остаётся на месте нетронутым.
@MainActor
public struct LegacyDownloadsImport {
    public struct Report: Equatable, Sendable {
        /// Файл перенесён.
        public var moved: [String] = []
        /// Файла не было: ролик поставлен на скачивание заново.
        public var queued: [String] = []
        /// Файл остался на прежнем месте.
        public var kept: [String] = []
    }

    package struct Record: Decodable {
        let videoId: String
        let title: String
        let channelTitle: String
        let thumbnailURL: URL?
        let duration: Double
        let fileURL: URL
        let downloadedAt: Date?
        let kind: OfflineMediaKind?
        let status: String?
        let managedHLSPath: [String]?

        var video: Video {
            Video(id: videoId, title: title, channelTitle: channelTitle, thumbnailURL: thumbnailURL, duration: duration)
        }
    }

    private struct Item {
        let video: Video
        let kind: OfflineMediaKind
        let file: URL?
        let savedAt: Date
        let row: Int?
        var cancelled = false
    }

    private let library: PinnedStreamLibrary
    private let directory: URL
    private let fm = FileManager.default
    private var manifest: URL { directory.appendingPathComponent("manifest.json") }

    public init(library: PinnedStreamLibrary) {
        self.library = library
        directory = library.files.container.appendingPathComponent("Documents/SmartTubeDownloads", isDirectory: true)
    }

    public func run() async -> Report {
        var report = Report()
        guard fm.fileExists(atPath: directory.path) else { return report }
        guard let rows = readRows() else { return report } // нечитаемый список не повод терять файлы
        var keptRows = Set<Int>()
        // Видео раньше звука: звук того же ролика тогда уже лишний.
        for item in await items(rows).sorted(by: { $0.kind == .video && $1.kind == .audio }) {
            switch await settle(item) {
            case .moved: report.moved.append(item.video.id)
            case .queued: report.queued.append(item.video.id)
            case .kept:
                report.kept.append(item.video.id)
                if let row = item.row { keptRows.insert(row) }
            case .dropped: break
            }
        }
        cleanUp(rows: rows, keep: keptRows)
        return report
    }

    // MARK: Один ролик

    private enum Outcome { case moved, queued, kept, dropped }

    private func settle(_ item: Item) async -> Outcome {
        let id = item.video.id
        guard let source = item.file else {
            if item.cancelled || library.entry(id) != nil { return .dropped }
            let pinned = await library.pin(item.video, progress: 0, isComplete: false, audioOnly: item.kind == .audio)
            return pinned ? .queued : .kept
        }
        if let old = library.entry(id) {
            let covers = old.isComplete && (item.kind == .audio || !old.isAudioOnly)
                && (old.file == nil || library.fileURL(id) != nil)
            if covers {
                discard(source, unless: library.fileURL(id))
                return .moved
            }
            // Сохраняется видео, а здесь только звук: подождём, пока видео докачается.
            if !old.isComplete, !old.isAudioOnly, item.kind == .audio { return .kept }
        }
        do {
            let file = try await library.files.adopt(source, videoID: id, kind: item.kind)
            try await library.attach(file, to: item.video, savedAt: item.savedAt)
            guard let installed = library.fileURL(id) else { return .kept }
            discard(source, unless: installed)
            return .moved
        } catch {
            return .kept
        }
    }

    private func discard(_ source: URL, unless installed: URL?) {
        // Пакет системы не копируется, поэтому его старый адрес и есть новый.
        guard source.standardizedFileURL != installed?.standardizedFileURL else { return }
        try? fm.removeItem(at: source)
    }

    // MARK: Что лежит в папке

    private func readRows() -> [[String: Any]]? {
        guard fm.fileExists(atPath: manifest.path) else { return [] }
        guard let data = try? Data(contentsOf: manifest) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    }

    private func items(_ rows: [[String: Any]]) async -> [Item] {
        var files = mediaFiles()
        var result: [Item] = []
        for (row, raw) in rows.enumerated() {
            guard let data = try? JSONSerialization.data(withJSONObject: raw),
                  let record = try? JSONDecoder().decode(Record.self, from: data) else { continue }
            let kind = record.kind ?? .video
            let file = locate(record, kind: kind, in: files)
            files.removeAll { $0 == file }
            result.append(Item(video: record.video, kind: kind, file: file, savedAt: record.downloadedAt ?? date(file),
                               row: row, cancelled: record.status == "cancelled"))
        }
        // Файлы без записи: прежняя версия потеряла их из списка, но не удалила.
        for file in files {
            guard let id = Self.owner(of: file) else { continue }
            var video = Video(id: id, title: "", channelTitle: "")
            video.thumbnailURL = URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
            video.duration = (try? await AVURLAsset(url: file).load(.duration))?.seconds
            result.append(Item(video: video, kind: Self.audioTypes.contains(file.pathExtension.lowercased()) ? .audio : .video,
                               file: file, savedAt: date(file), row: nil))
        }
        return result
    }

    private static let audioTypes: Set<String> = ["m4a", "aac", "mp3"]
    private static let videoTypes: Set<String> = ["mp4", "m4v", "mov"]

    private func mediaFiles() -> [URL] {
        let types = Self.audioTypes.union(Self.videoTypes)
        return ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                             options: .skipsHiddenFiles)) ?? [])
            .filter { types.contains($0.pathExtension.lowercased())
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func locate(_ record: Record, kind: OfflineMediaKind, in files: [URL]) -> URL? {
        if let path = record.managedHLSPath {
            guard path.last?.hasSuffix(".movpkg") == true else { return nil }
            return library.files.url(SavedFile(path: path, kind: kind))
        }
        if let named = files.first(where: { $0.lastPathComponent == record.fileURL.lastPathComponent }) { return named }
        let types = kind == .audio ? Self.audioTypes : Self.videoTypes
        let own = files.filter { types.contains($0.pathExtension.lowercased()) && Self.owner(of: $0) == record.videoId }
        return own.count == 1 ? own[0] : nil
    }

    /// Имена прежней версии: `<ролик>.<тип>` или `<ролик>-<UUID>.<тип>`.
    package static func owner(of file: URL) -> String? {
        guard var stem = file.deletingPathExtension().lastPathComponent.removingPercentEncoding else { return nil }
        if stem.count > 37, UUID(uuidString: String(stem.suffix(36))) != nil { stem = String(stem.dropLast(37)) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        return stem.count == 11 && stem.unicodeScalars.allSatisfy(allowed.contains) ? stem : nil
    }

    private func date(_ file: URL?) -> Date {
        (try? file?.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
    }

    // MARK: Уборка

    /// Папка удаляется целиком, только когда в ней не осталось ни роликов, ни чужих файлов.
    private func cleanUp(rows: [[String: Any]], keep: Set<Int>) {
        let visible = (try? fm.contentsOfDirectory(atPath: directory.path))?
            .filter { !$0.hasPrefix(".") && $0 != "manifest.json" } ?? ["?"]
        if keep.isEmpty, visible.isEmpty {
            try? fm.removeItem(at: directory)
            return
        }
        let rest = rows.enumerated().filter { keep.contains($0.offset) }.map(\.element)
        guard rest.count != rows.count, let data = try? JSONSerialization.data(withJSONObject: rest) else { return }
        try? data.write(to: manifest, options: .atomic)
    }
}
