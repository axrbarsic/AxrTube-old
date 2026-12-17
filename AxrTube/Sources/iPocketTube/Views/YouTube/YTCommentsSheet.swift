#if os(iOS)
import SwiftUI
import iPocketTubeCore

/// YouTube comments panel: server sort chips, endless list, expandable replies.
struct YTCommentsSheet: View {
    let videoID: String
    var onClose: (() -> Void)? = nil

    @Environment(\.innerTubeAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var page = CommentsPage.empty
    @State private var sort: CommentSortOption?
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var failedReload = false
    @State private var failedSort: CommentSortOption?
    @State private var failedMore = false
    @State private var generation = UUID()
    @State private var seenPageTokens = Set<String>()
    @State private var replies: [String: ReplyPage] = [:]
    @State private var loadingReplies = Set<String>()
    @State private var failedReplies = Set<String>()

    private struct ReplyPage {
        var comments: [iPocketTubeCore.Comment] = []
        var nextToken: String?
        var seenTokens = Set<String>()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(YTColor.divider)
            content
        }
        .background(YTColor.background)
        .task(id: videoID) { await reload(nil, reset: true) }
        .onDisappear { generation = UUID() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Комментарии").font(.system(size: 18, weight: .bold))
                Spacer()
                Button { if let onClose { onClose() } else { dismiss() } } label: {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .medium)).frame(width: 40, height: 40)
                }
                .accessibilityLabel("Закрыть")
            }
            if page.sortOptions.count > 1 {
                HStack(spacing: 8) {
                    ForEach(page.sortOptions) { option in
                        let selected = option == (sort ?? page.sortOptions.first)
                        Button {
                            guard !selected else { return }
                            Task { await reload(option) }
                        } label: {
                            Text(option.title)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(selected ? YTColor.chipSelectedText : YTColor.primaryText)
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .background(selected ? YTColor.chipSelected : YTColor.chip, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoading)
                    }
                }
            }
        }
        .foregroundStyle(YTColor.primaryText)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var content: some View {
        if isLoading && page.comments.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if failedReload {
                        Button("Не удалось загрузить комментарии. Повторить") {
                            Task { await reload(failedSort) }
                        }
                    } else if isLoading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if page.comments.isEmpty && page.nextToken == nil {
                        Text("Комментариев пока нет").foregroundStyle(YTColor.secondaryText)
                    }
                    let lastID = page.comments.last?.id
                    ForEach(page.comments) { comment in
                        VStack(alignment: .leading, spacing: 10) {
                            CommentRowView(comment: comment)
                            repliesBlock(for: comment)
                        }
                        .onAppear {
                            if comment.id == lastID && !failedMore { Task { await loadMore() } }
                        }
                    }
                    if isLoadingMore {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if page.nextToken != nil && !isLoading {
                        Button(failedMore ? "Не удалось загрузить ещё. Повторить" : "Ещё комментарии") {
                            Task { await loadMore() }
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    @ViewBuilder private func repliesBlock(for comment: iPocketTubeCore.Comment) -> some View {
        let id = comment.id
        let loaded = replies[id]
        let token = loaded == nil ? page.replyTokens[id] : loaded?.nextToken
        if loaded != nil || token != nil {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(loaded?.comments ?? []) { CommentRowView(comment: $0) }
                if let token {
                    Button {
                        Task { await loadReplies(id, token: token) }
                    } label: {
                        HStack(spacing: 6) {
                            if loadingReplies.contains(id) { ProgressView().controlSize(.small) }
                            Text(failedReplies.contains(id) ? "Не удалось загрузить ответы. Повторить"
                                 : (loaded == nil ? page.replyLabels[id] ?? "Ответы" : "Ещё ответы"))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(YTColor.accent)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading || loadingReplies.contains(id))
                }
            }
            .padding(.leading, 46)
        }
    }

    // MARK: Loading

    private func reload(_ option: CommentSortOption?, reset: Bool = false) async {
        let id = UUID()
        generation = id
        if reset {
            page = .empty
            sort = nil
            replies = [:]
            seenPageTokens = []
        }
        let options = page.sortOptions
        isLoading = true
        isLoadingMore = false
        loadingReplies = []
        failedReload = false
        failedSort = nil
        defer { if generation == id { isLoading = false } }
        do {
            var next: CommentsPage
            if let option {
                next = try await api.fetchCommentsPage(continuation: option.token)
            } else {
                next = try await api.fetchCommentsPage(videoId: videoID)
            }
            guard !Task.isCancelled, generation == id else { return }
            if next.sortOptions.isEmpty { next.sortOptions = options }
            var seen = Set<String>()
            next.comments = next.comments.filter { seen.insert($0.id).inserted }
            replies = [:]
            seenPageTokens = option.map { Set([$0.token]) } ?? []
            if let nextToken = next.nextToken, seenPageTokens.contains(nextToken) { next.nextToken = nil }
            failedMore = false
            failedReplies = []
            page = next
            sort = option
        } catch {
            guard !Task.isCancelled, generation == id else { return }
            // Keep the old selected chip and rows until the new page succeeds.
            failedReload = true
            failedSort = option
        }
    }

    private func loadMore() async {
        guard let token = page.nextToken, !isLoading, !isLoadingMore else { return }
        let id = generation
        isLoadingMore = true
        failedMore = false
        defer { if generation == id { isLoadingMore = false } }
        do {
            let next = try await api.fetchCommentsPage(continuation: token)
            guard !Task.isCancelled, generation == id, page.nextToken == token else { return }
            var known = Set(page.comments.map(\.id))
            page.comments += next.comments.filter { known.insert($0.id).inserted }
            page.replyTokens.merge(next.replyTokens) { _, newer in newer }
            page.replyLabels.merge(next.replyLabels) { _, newer in newer }
            seenPageTokens.insert(token)
            page.nextToken = next.nextToken.flatMap { seenPageTokens.contains($0) ? nil : $0 }
        } catch {
            guard !Task.isCancelled, generation == id else { return }
            failedMore = true
        }
    }

    private func loadReplies(_ id: String, token: String) async {
        guard !isLoading, loadingReplies.insert(id).inserted else { return }
        let request = generation
        failedReplies.remove(id)
        defer { if generation == request { loadingReplies.remove(id) } }
        do {
            let next = try await api.fetchCommentsPage(continuation: token)
            guard !Task.isCancelled, generation == request else { return }
            var loaded = replies[id] ?? ReplyPage()
            var known = Set(loaded.comments.map(\.id))
            loaded.comments += next.comments.filter { known.insert($0.id).inserted }
            loaded.seenTokens.insert(token)
            loaded.nextToken = next.nextToken.flatMap { loaded.seenTokens.contains($0) ? nil : $0 }
            replies[id] = loaded
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            failedReplies.insert(id)
        }
    }
}
#endif
