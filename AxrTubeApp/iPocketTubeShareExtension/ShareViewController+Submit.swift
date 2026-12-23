import UIKit
import UniformTypeIdentifiers
import iPocketTubeCore
import os

private let shareLog = Logger(subsystem: "com.void.ipockettube.app.shareextension", category: "Share")

extension ShareViewController {
    @objc func openButtonTapped() {
        guard case .video(let id) = content,
              let intent = submit(.openVideo, value: id)
        else { return }
        openButton.isEnabled = false
        iPocketTubeHaptics.shared.perform(.safariOpen)
        logLabel.text = String(localized: "Open AxrTube to play this video.")
        // Pass the opaque intent ID, not the URL or video ID. If the host
        // doesn't allow opening the app, its next activation drains the inbox.
        guard let context = extensionContext,
              let link = URL(string: "ipockettube://share/\(intent.id.uuidString)")
        else { return }
        context.open(link) { [weak self] didOpen in
            if didOpen {
                Task { @MainActor [weak self] in self?.finish() }
            }
        }
    }

    @objc func watchLaterButtonTapped() {
        guard case .video(let id) = content,
              submit(.watchLater, value: id) != nil
        else { return }
        markQueued(watchLaterButton, title: String(localized: "Queued for Watch Later"))
        logLabel.text = String(localized: "Open AxrTube to finish saving to Watch Later.")
    }

    @objc func addToQueueButtonTapped() {
        guard case .video(let id) = content,
              submit(.enqueueVideo, value: id) != nil
        else { return }
        markQueued(addToQueueButton, title: String(localized: "Added to Queue"))
        logLabel.text = String(localized: "Available the next time you open AxrTube.")
    }

    @objc func addToRSSButtonTapped() {
        guard case .feed(let url) = content,
              submit(.subscribeRSS, value: url.absoluteString) != nil
        else { return }
        markQueued(addToRSSButton, title: String(localized: "Added to RSS Feeds"))
        logLabel.text = String(localized: "Available the next time you open AxrTube.")
    }

    private func submit(_ kind: ShareIntentInbox.Kind, value: String) -> ShareIntentInbox.Intent? {
        guard !finished else { return nil }
        do {
            let intent = try ShareIntentInbox.shared().submit(kind, value: value)
            submitted = true
            return intent
        } catch {
            shareLog.error("Could not persist share intent")
            logLabel.text = String(localized: "Could not save to AxrTube. Try again.")
            iPocketTubeHaptics.shared.perform(.operationFailed)
            return nil
        }
    }

    private func markQueued(_ button: UIButton, title: String) {
        button.isEnabled = false
        var configuration = button.configuration
        configuration?.title = title
        button.configuration = configuration
        iPocketTubeHaptics.shared.perform(.operationSucceeded)
    }

    func extractAndPrepare() async {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            if !Task.isCancelled { showInvalidInput() }
            return
        }

        var urls: [URL] = []
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            guard !Task.isCancelled, !finished else { return }
            if let url = await loadURL(from: provider), !urls.contains(url) {
                urls.append(url)
            }
        }
        guard !Task.isCancelled, !finished else { return }

        if let id = urls.lazy.compactMap({ url -> String? in
            guard url.user == nil, url.password == nil, url.port == nil,
                  let id = YouTubeLinkHandler.videoID(from: url),
                  ShareIntentInbox.isValidVideoID(id)
            else { return nil }
            return id
        }).first {
            show(.video(id))
            return
        }
        if let feed = urls.lazy.compactMap(ShareIntentInbox.canonicalRSSFeedURL).first {
            show(.feed(feed))
            return
        }

        let resolver = URLVideoResolver()
        for url in urls.prefix(4) {
            guard !Task.isCancelled, !finished else { return }
            if let id = await resolver.resolve(url: url), !Task.isCancelled, !finished {
                show(.video(id))
                return
            }
        }
        if !Task.isCancelled, !finished { showInvalidInput() }
    }

    private func show(_ content: Content) {
        self.content = content
        spinner.stopAnimating()
        statusLabel.isHidden = true
        if case .feed = content {
            openButton.isHidden = true
            watchLaterButton.isHidden = true
            addToQueueButton.isHidden = true
            addToRSSButton.isHidden = false
        }
        buttonStack.isHidden = false
    }

    private func showInvalidInput() {
        spinner.stopAnimating()
        statusLabel.text = String(localized: "Cannot find a YouTube video URL.")
        // Leave the status visible; close and cancellation still never enqueue.
    }

    private func loadURL(from provider: NSItemProvider) async -> URL? {
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
            if let url = loaded as? URL { return url }
            if let text = loaded as? String, let url = URL(string: text) { return url }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let text = (try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)) as? String {
            return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    func finish() {
        guard !finished else { return }
        finished = true
        extractionTask?.cancel()
        if submitted {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            extensionContext?.cancelRequest(
                withError: NSError(domain: "com.void.ipockettube.share", code: NSUserCancelledError)
            )
        }
    }
}
