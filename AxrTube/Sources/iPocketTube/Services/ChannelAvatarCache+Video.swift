import Foundation
import iPocketTubeCore

extension ChannelAvatarCache {
    /// Аватар канала для карточки, в ответе на которую YouTube его не прислал.
    func avatar(for video: Video, api: InnerTubeAPI) async -> URL? {
        guard PlaybackPolicy.current.allows(.artwork), video.channelAvatarURL == nil,
              let id = video.channelId, !id.isEmpty, !id.hasPrefix("@") else { return nil }
        return await avatar(for: id) { try? await api.fetchChannelThumbnailURL(channelId: id) }
    }
}
