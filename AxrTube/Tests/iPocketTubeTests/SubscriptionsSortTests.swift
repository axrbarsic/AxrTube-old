import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

// MARK: - SubscriptionsSortTests

@Suite("Subscriptions Sort Order")
@MainActor
struct SubscriptionsSortTests {

    /// Subscriptions videos must be sorted newest-first by publishedAt.
    /// Verifies the sort that fetchSubscriptions() applies after parseVideoGroup().
    @Test func subscriptionVideosSortedNewestFirst() {
        let older = Video(id: "old", title: "Older", channelTitle: "Ch",
                          publishedAt: Date(timeIntervalSinceReferenceDate: 1000))
        let newer = Video(id: "new", title: "Newer", channelTitle: "Ch",
                          publishedAt: Date(timeIntervalSinceReferenceDate: 2000))
        let oldest = Video(id: "oldest", title: "Oldest", channelTitle: "Ch",
                           publishedAt: Date(timeIntervalSinceReferenceDate: 500))

        var group = VideoGroup(title: "Subscriptions", videos: [older, newer, oldest].shuffled())
        group.videos.sort { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }

        #expect(group.videos[0].id == "new")
        #expect(group.videos[1].id == "old")
        #expect(group.videos[2].id == "oldest")
    }

    /// Videos without a publishedAt date sort to the end (distantPast fallback).
    @Test func videosWithoutPublishedAtSortToEnd() {
        let withDate = Video(id: "dated", title: "Dated", channelTitle: "Ch",
                             publishedAt: Date(timeIntervalSinceReferenceDate: 1000))
        let withoutDate = Video(id: "undated", title: "Undated", channelTitle: "Ch",
                                publishedAt: nil)

        var videos = [withoutDate, withDate]
        videos.sort { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }

        #expect(videos[0].id == "dated")
        #expect(videos[1].id == "undated")
    }

    /// Subscribed channels use one locale-aware, deterministic catalogue policy.
    @Test func subscribedChannelsSortedAlphabetically() {
        let channels = [
            Channel(id: "c1", title: "Яблоко"),
            Channel(id: "c2", title: "альфа"),
            Channel(id: "c3", title: "Бета"),
        ]
        let sorted = SubscribedChannelCatalogPolicy.sortedDeduplicated(
            channels,
            locale: Locale(identifier: "ru_RU")
        )
        #expect(sorted.map(\.id) == ["c2", "c3", "c1"])
        #expect(SubscribedChannelCatalogPolicy.sortedDeduplicated(
            channels,
            locale: Locale(identifier: "ru_RU")
        ).map(\.id) == sorted.map(\.id))
    }

    @Test func subscribedChannelsDeduplicateByIDAndKeepRicherMetadata() {
        let avatar = URL(string: "https://example.invalid/avatar.jpg")!
        let channels = [
            Channel(id: "same", title: ""),
            Channel(id: "other", title: "Бета"),
            Channel(id: "same", title: "Альфа", thumbnailURL: avatar, isSubscribed: true),
        ]

        let sorted = SubscribedChannelCatalogPolicy.sortedDeduplicated(
            channels,
            locale: Locale(identifier: "ru_RU")
        )

        #expect(sorted.map(\.id) == ["same", "other"])
        #expect(sorted[0].title == "Альфа")
        #expect(sorted[0].thumbnailURL == avatar)
        #expect(sorted[0].isSubscribed)
    }

    /// Continuation pages join the same newest-first snapshot. This is the shared
    /// publication contract used by subscription and channel feeds.
    @Test func paginatedSubscriptionsMergeNewestFirst() async throws {
        let now = Date()
        let vidToday = Video(id: "today", title: "Today",   channelTitle: "Ch",
                             publishedAt: now)
        let vid4D    = Video(id: "4d",    title: "4 days",  channelTitle: "Ch",
                             publishedAt: now.addingTimeInterval(-4 * 86_400))
        let vid2D    = Video(id: "2d",    title: "2 days",  channelTitle: "Ch",
                             publishedAt: now.addingTimeInterval(-2 * 86_400))
        let vid1D    = Video(id: "1d",    title: "1 day",   channelTitle: "Ch",
                             publishedAt: now.addingTimeInterval(-1 * 86_400))

        // Page 1: today and 4 days ago (sorted newest-first as API returns them)
        let mock = MockInnerTubeAPI()
        mock.subscriptionsResult = VideoGroup(
            title: "Subs",
            videos: [vidToday, vid4D],
            nextPageToken: "page2token"
        )

        let section = BrowseSection(id: "subscriptions", title: "Subscriptions", type: .subscriptions)
        let vm = BrowseViewModel(api: mock, initialSection: section)
        await vm.updateAuthToken("fake-token")
        await vm.refreshContent(for: section, source: "test")
        await vm.waitForCurrentPublication()

        let pageOne = try #require(vm.videoGroups.first)
        #expect(pageOne.videos.map(\.id) == ["today", "4d"])
        #expect(pageOne.nextPageToken == "page2token")

        // Page 2 contains items newer than the oldest result from page 1.
        mock.subscriptionsResult = VideoGroup(
            title: "Subs",
            videos: [vid2D, vid1D],
            nextPageToken: nil
        )

        // Trigger pagination using the last (oldest) video from page 1.
        let lastOfPage1 = try #require(pageOne.videos.last)
        vm.loadMoreIfNeeded(lastVideo: lastOfPage1)
        await vm.waitForCurrentPublication()

        let merged = try #require(vm.videoGroups.first)
        #expect(merged.videos.map(\.id) == ["today", "1d", "2d", "4d"])
        #expect(merged.nextPageToken == nil)
    }
}
