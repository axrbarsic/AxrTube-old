#if os(iOS)
import SwiftUI
import iPocketTubeCore

// MARK: - SearchView
//
// Search interface with live suggestions and paginated results.
// Mirrors the Android `SearchTagsActivity`.

public struct SearchView: View {
    @Environment(SearchViewModel.self) var vm
    @Environment(\.innerTubeAPI) private var api
    @Environment(SettingsStore.self) var store
    @State private var channelDestination: ChannelDestination?
    @State private var showFilterSheet = false
    @FocusState var isSearchFocused: Bool
    @Environment(PlayerRouter.self) private var playerRouter
    @State private var showVoiceSearch = false
    @State private var channelSearch = ChannelSearchModel()
    @State private var selectedPlaylist: Video?
    @State private var shortsLaunch: ShortsLaunch?

    /// Set when search is presented over a tab (YouTube style): shows a back button.
    var onClose: (() -> Void)? = nil

    public init() {}

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            searchBar
            if !vm.query.isEmpty {
                filterChipsRow
            }
            Group {
                if isSearchFocused {
                    suggestionsListView
                } else if vm.hasActiveSearch {
                    resultsView
                } else {
                    // YouTube shows recent searches and suggestions, not a feed.
                    suggestionsListView
                }
            }
        }
        .iPocketTubeScreenSurface()
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $channelDestination) { dest in
            ChannelView(channelId: dest.channelId, catalogContext: .search)
        }
        .sheet(isPresented: $showFilterSheet) {
            SearchFilterSheet(current: vm.filter) { newFilter in
                vm.applyFilter(newFilter)
            }
        }
        .sheet(isPresented: $showVoiceSearch) {
            YTVoiceSearchSheet { text in
                vm.query = text
                vm.search()
            }
        }
        .navigationDestination(item: $selectedPlaylist) { stub in
            PlaylistView(playlistId: stub.id, playlistTitle: stub.title, api: api, catalogContext: .search)
                .toolbar(.visible, for: .navigationBar)
        }
        .fullScreenCover(item: $shortsLaunch) { launch in
            YTShortsPager(videos: launch.videos, startID: launch.startID, onClose: { shortsLaunch = nil })
                .ignoresSafeArea()
        }
        .task(id: channelQuery) {
            channelSearch.reset()
            if let query = channelQuery { await channelSearch.load(query, api: api) }
        }
        .task(id: vm.query) { await vm.updateSuggestions(for: vm.query) }
        .onChange(of: isSearchFocused) { _, focused in
            if focused { Task { await vm.updateSuggestions(for: vm.query) } }
        }
        .onChange(of: vm.query) { _, newQuery in
            if newQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               vm.hasActiveSearch {
                vm.resetToDiscovery()
            }
        }
        .onAppear {
            if vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               vm.hasActiveSearch {
                vm.resetToDiscovery()
            }
            if onClose != nil, !vm.hasActiveSearch { isSearchFocused = true }
        }
    }

    // MARK: - Search bar

    private var searchBar: some View {
        @Bindable var vm = vm
        return HStack(spacing: 8) {
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Назад")
            }
            Image(systemName: AppSymbol.search)
                .foregroundStyle(.secondary)
            TextField("Введите запрос", text: $vm.query)
                .focused($isSearchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityIdentifier("search.bar")
                .textInputAutocapitalization(.never)
                .onSubmit {
                    iPocketTubeHaptics.shared.perform(.searchSubmit)
                    vm.search()
                    isSearchFocused = false
                }
            if !vm.query.isEmpty {
                Button {
                    iPocketTubeHaptics.shared.perform(.searchClear)
                    vm.resetToDiscovery()
                } label: {
                    Image(systemName: AppSymbol.xmarkCircle)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityIdentifier("search.clearButton")
            }
            // YouTube: microphone beside the field; history lives in suggestions.
            Button {
                iPocketTubeHaptics.shared.perform(.primaryAction)
                isSearchFocused = false
                showVoiceSearch = true
            } label: {
                Image(systemName: "mic.fill")
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Голосовой поиск")
            .accessibilityIdentifier("search.voiceButton")
            Button {
                iPocketTubeHaptics.shared.perform(.filterPresentation)
                showFilterSheet = true
            } label: {
                Image(systemName: vm.filter.isDefault ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .iPocketTubeEDRPressEffect(
                enabled: store.settings.experimentalEDRPressGlowEnabled,
                cornerRadius: 22
            )
            .accessibilityIdentifier("search.filterButton")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .iPocketTubeGlassSurface(cornerRadius: 16, interactive: true)
        .padding(.horizontal, iPocketTubeVisualTokens.horizontalPadding)
        .padding(.bottom, 4)
    }

    // MARK: - Active filter chips

    @ViewBuilder
    private var filterChipsRow: some View {
        if !vm.filter.isDefault {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if vm.filter.sortOrder != .relevance {
                        FilterChip(label: LocalizedStringKey(vm.filter.sortOrder.label)) {
                            iPocketTubeHaptics.shared.perform(.filterChange)
                            var f = vm.filter; f.sortOrder = .relevance; vm.applyFilter(f)
                        }
                    }
                    if vm.filter.uploadDate != .anytime {
                        FilterChip(label: LocalizedStringKey(vm.filter.uploadDate.label)) {
                            iPocketTubeHaptics.shared.perform(.filterChange)
                            var f = vm.filter; f.uploadDate = .anytime; vm.applyFilter(f)
                        }
                    }
                    if vm.filter.type != .any {
                        FilterChip(label: LocalizedStringKey(vm.filter.type.label)) {
                            iPocketTubeHaptics.shared.perform(.filterChange)
                            var f = vm.filter; f.type = .any; vm.applyFilter(f)
                        }
                    }
                    if vm.filter.duration != .any {
                        FilterChip(label: LocalizedStringKey(vm.filter.duration.label)) {
                            iPocketTubeHaptics.shared.perform(.filterChange)
                            var f = vm.filter; f.duration = .any; vm.applyFilter(f)
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
            Divider()
        }
    }

    // MARK: - Results

    private var visibleSearchResults: [Video] {
        FeedCatalogPolicy.visibleVideos(
            vm.results,
            showShorts: store.settings.showShorts
        )
        .filter { !store.settings.hideLiveShorts || !($0.isLive && $0.isShort) }
        .filter { !store.settings.hideVideoPremieres || !$0.isUpcoming }
    }

    private var channelQuery: String? { vm.filter.isDefault ? vm.activeQuery : nil }

    /// YouTube results: matching channels first, then videos in service order.
    /// A tap plays that video only; autoplay continues with recommendations.
    private var resultsView: some View {
        let displayResults = visibleSearchResults
        let channels = channelSearch.channels(for: channelQuery)
        let isSearchingChannels = channelSearch.isSearching(channelQuery)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(channels) { channel in
                    YTSearchChannelRow(channel: channel) {
                        NotificationCenter.default.post(name: .openChannel, object: nil, userInfo: ["channelId": channel.id])
                    }
                }
                ForEach(displayResults) { video in
                    YTVideoCard(video: video, onSelect: { selectResult(video, in: displayResults) })
                        .onAppear { if video.id == displayResults.last?.id { vm.loadMore() } }
                }
                if vm.isLoading && displayResults.isEmpty {
                    ForEach(0..<3, id: \.self) { _ in YTVideoCardSkeleton() }
                } else if vm.isLoading || isSearchingChannels {
                    ProgressView().frame(maxWidth: .infinity).padding()
                } else if vm.error != nil || (channelSearch.hasFailed && displayResults.isEmpty) {
                    YTFeedMessage(title: "Не удалось загрузить результаты", actionTitle: "Повторить") {
                        Task { await refreshResults() }
                    }
                } else if vm.canLoadMore {
                    // A filtered page may have no visible cards. Leave a way to
                    // advance the continuation without a last-cell appearance.
                    YTFeedMessage(title: displayResults.isEmpty ? "На этой странице нет подходящих роликов" : "Есть ещё результаты",
                                  actionTitle: "Загрузить ещё", action: vm.loadMore)
                        .accessibilityIdentifier("search.loadMore")
                } else if displayResults.isEmpty && channels.isEmpty {
                    noResultsView
                }
            }
        }
        .background(YTColor.background)
        .refreshable { await refreshResults() }
        .accessibilityIdentifier("search.results")
        .scrollDismissesKeyboard(.immediately)
    }

    private func refreshResults() async {
        await vm.refreshSearch()
        if let query = channelQuery { await channelSearch.load(query, api: api) }
    }

    private func selectResult(_ video: Video, in results: [Video]) {
        if video.playlistId == video.id {
            selectedPlaylist = video
        } else if video.isShort {
            let shorts = results.filter(\.isShort)
            shortsLaunch = ShortsLaunch(videos: shorts, startID: video.id)
        } else {
            playerRouter.open(video: video, api: api)
        }
    }
}

#endif
