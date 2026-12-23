import Foundation

// MARK: - Notification names

extension Notification.Name {
    /// Posted when the user selects "Open Channel" from a video's context menu.
    /// userInfo keys: "channelId", "channelTitle"
    static let openChannel = Notification.Name("com.ipockettube.openChannel")
    /// Posted when a feature requests navigation to the Search tab (e.g. empty-state CTA).
    static let navigateToSearch = Notification.Name("com.ipockettube.navigateToSearch")
    // hideVideoFromFeed and hideChannelFromFeed are defined in iPocketTubeCore/FeedFeedbackNotifications.swift
}
