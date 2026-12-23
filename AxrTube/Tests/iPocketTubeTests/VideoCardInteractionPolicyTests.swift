import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@Suite("Video card intent isolation")
struct VideoCardInteractionPolicyTests {
    @Test("Card surface tap never presents the player")
    func surfaceTapDoesNotPresentPlayer() {
        #expect(VideoCardInteractionPolicy.presentation(for: .surfaceTap) == .none)
    }

    @Test("Download intent never presents the player")
    func downloadDoesNotPresentPlayer() {
        #expect(VideoCardInteractionPolicy.presentation(for: .download) == .none)
    }

    @Test("Playback intent opens the watch page, like YouTube")
    func playbackOpensWatchPage() {
        #expect(VideoCardInteractionPolicy.presentation(for: .playback) == .player)
    }

    @Test("Download state preserves transcript and menu capabilities")
    func downloadPreservesCapabilities() {
        for isDownloading in [false, true] {
            let capabilities = VideoCardInteractionPolicy.capabilities(
                whileDownloading: isDownloading
            )
            #expect(capabilities.contains(.transcript))
            #expect(capabilities.contains(.menuActions))
        }
    }
}
