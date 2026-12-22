import Foundation
import Testing
@testable import iPocketTube

@Suite("Brave Playlist MIME detector port")
struct BravePlaylistMimeTypeDetectorTests {
    @Test("Detects media from URL and response MIME type")
    func metadataDetection() throws {
        let url = try #require(URL(string: "https://example.com/movie.m4v"))
        #expect(PlaylistMimeTypeDetector(url: url).fileExtension == "m4v")
        #expect(PlaylistMimeTypeDetector(mimeType: "video/quicktime").fileExtension == "mov")
        #expect(PlaylistMimeTypeDetector(mimeType: "Video/MP4 ; codecs=avc1.42E01E").fileExtension == "mp4")
    }

    @Test("Detects an ISO MP4 file signature")
    func signatureDetection() {
        let signature = Data([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D])
        let detector = PlaylistMimeTypeDetector(data: signature)
        #expect(detector.mimeType == "video/mp4")
        #expect(detector.fileExtension == "mp4")
    }

    @Test func distinguishesMP3WebMAndMatroska() {
        let id3 = PlaylistMimeTypeDetector(data: Data([0x49, 0x44, 0x33]))
        #expect(id3.mimeType == "audio/mpeg")
        #expect(id3.fileExtension == "mp3")
        let magic: [UInt8] = [0x1A, 0x45, 0xDF, 0xA3]
        let docType: [UInt8] = [0x42, 0x82]
        let webm = Data(magic + [0x87] + docType + [0x84]) + Data("webm".utf8)
        let mkv = Data(magic + [0x8B] + docType + [0x88]) + Data("matroska".utf8)
        #expect(PlaylistMimeTypeDetector(data: webm).fileExtension == "webm")
        #expect(PlaylistMimeTypeDetector(data: mkv).fileExtension == "mkv")
        #expect(PlaylistMimeTypeDetector(data: mkv.dropLast()).fileExtension == nil)
        #expect(PlaylistMimeTypeDetector(data: Data(magic)).fileExtension == nil)
        let buffered = Data([0xFF]) + webm
        #expect(PlaylistMimeTypeDetector(data: buffered.dropFirst()).fileExtension == "webm")
    }

    @Test func recognizesHLSOnlyFromRealMetadataOrPlaylistHeader() {
        let html = PlaylistMimeTypeDetector(data: Data("<html>Not media</html>".utf8))
        #expect(html.mimeType == nil)
        #expect(html.fileExtension == nil)
        #expect(!html.isHLS)
        let playlist = PlaylistMimeTypeDetector(data: Data("#EXTM3U\r\n#EXT-X-VERSION:3\r\n".utf8))
        #expect(playlist.isHLS)
        #expect(playlist.fileExtension == nil)
        #expect(PlaylistMimeTypeDetector(mimeType: "application/vnd.apple.mpegurl; charset=utf-8").isHLS)
    }

    @Test func progressiveStagingDoesNotRenameAPlaylistOrUnknownFileToMP4() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("#EXTM3U\n#EXT-X-ENDLIST\n".utf8).write(to: file)
        #expect(throws: PlaylistDownloadError.self) {
            try PlaylistDownloadBackend.progressiveFileExtension(at: file, source: nil, contentType: "video/mp4")
        }
        try Data("<html>Not media</html>".utf8).write(to: file)
        #expect(throws: PlaylistDownloadError.self) {
            try PlaylistDownloadBackend.progressiveFileExtension(at: file, source: nil, contentType: nil)
        }
    }

    @Test func wifiOnlyBackgroundSessionConfigurationsDisallowCellular() {
        for id in PlaylistDownloadBackend.BackgroundSession.allCases {
            let config = id.configuration()
            #expect(config.identifier == id.rawValue)
            #expect(config.allowsCellularAccess == (id == .file || id == .hls))
        }
    }
}
