import UIKit
import UniformTypeIdentifiers
import iPocketTubeCore
import os

private let shareLog = Logger(subsystem: "com.void.ipockettube.app.shareextension", category: "Share")

private enum ShareTheme {
    static let accent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.31, green: 1.00, blue: 0.58, alpha: 1)
            : UIColor(red: 0.025, green: 0.43, blue: 0.225, alpha: 1)
    }
    static let accentForeground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.00, green: 0.09, blue: 0.04, alpha: 1)
            : .white
    }
    static let surface = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.010, green: 0.042, blue: 0.029, alpha: 1)
            : UIColor(red: 0.953, green: 0.980, blue: 0.961, alpha: 1)
    }
    static let closeSurface = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.018, green: 0.068, blue: 0.044, alpha: 1)
            : UIColor(red: 0.900, green: 0.958, blue: 0.918, alpha: 1)
    }
}

/// A share sheet inspection is read-only. Only an explicit action button
/// writes an intent to the App Group inbox.
final class ShareViewController: UIViewController {
    private static let appearanceKey = "axrtube_share_appearance"
    private static let legacyAppearanceKey = "ipockettube_appearance"

    private enum Content {
        case video(String)
        case feed(URL)
    }

    private var content: Content?
    private var extractionTask: Task<Void, Never>?
    private var started = false
    private var finished = false
    private var submitted = false

    // MARK: - UI

    private let spinner: UIActivityIndicatorView = {
        let v = UIActivityIndicatorView(style: .medium)
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let openButton: UIButton = {
        var config = UIButton.Configuration.filled()
        config.title = String(localized: "Open in AxrTube")
        config.cornerStyle = .large
        config.baseBackgroundColor = ShareTheme.accent
        config.baseForegroundColor = ShareTheme.accentForeground
        let b = UIButton(configuration: config)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let watchLaterButton: UIButton = {
        var config = UIButton.Configuration.bordered()
        config.title = String(localized: "Add to Watch Later")
        config.cornerStyle = .large
        config.baseForegroundColor = ShareTheme.accent
        config.image = UIImage(
            systemName: "clock.badge.plus",
            withConfiguration: UIImage.SymbolConfiguration(scale: .small)
        )
        config.imagePadding = 6
        let b = UIButton(configuration: config)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let addToQueueButton: UIButton = {
        var config = UIButton.Configuration.bordered()
        config.title = String(localized: "Add to Queue")
        config.cornerStyle = .large
        config.baseForegroundColor = ShareTheme.accent
        config.image = UIImage(
            systemName: "list.bullet.indent",
            withConfiguration: UIImage.SymbolConfiguration(scale: .small)
        )
        config.imagePadding = 6
        let b = UIButton(configuration: config)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let addToRSSButton: UIButton = {
        var config = UIButton.Configuration.bordered()
        config.title = String(localized: "Add to RSS Feeds")
        config.cornerStyle = .large
        config.baseForegroundColor = ShareTheme.accent
        config.image = UIImage(
            systemName: "dot.radiowaves.left.and.right",
            withConfiguration: UIImage.SymbolConfiguration(scale: .small)
        )
        config.imagePadding = 6
        let b = UIButton(configuration: config)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.isHidden = true
        return b
    }()

    private let buttonStack: UIStackView = {
        let sv = UIStackView()
        sv.axis = .vertical
        sv.spacing = 12
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.isHidden = true
        return sv
    }()

    private let statusLabel: UILabel = {
        let l = UILabel()
        l.text = String(localized: "Looking for video\u{2026}")
        l.textColor = .secondaryLabel
        l.font = .systemFont(ofSize: 15)
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.text = "AxrTube"
        l.font = .systemFont(ofSize: 17, weight: .semibold)
        l.textColor = .label
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let closeButton: UIButton = {
        // Adaptive close control matching the app's semantic surface.
        let symCfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        let xmark = UIImage(systemName: "xmark", withConfiguration: symCfg)
        var cfg = UIButton.Configuration.plain()
        cfg.image = xmark
        cfg.baseForegroundColor = .secondaryLabel
        cfg.background.backgroundColor = ShareTheme.closeSurface
        cfg.background.cornerRadius = 15          // half of the 30 pt button size → perfect circle
        cfg.contentInsets = .zero
        let b = UIButton(configuration: cfg)
        b.accessibilityLabel = String(localized: "Close")
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let headerDivider: UIView = {
        let v = UIView()
        v.backgroundColor = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let logDivider: UIView = {
        let v = UIView()
        v.backgroundColor = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let logLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        l.textColor = .tertiaryLabel
        l.numberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        applySavedAppearance()
        view.backgroundColor = ShareTheme.surface
        preferredContentSize = CGSize(width: view.bounds.width, height: 372)

        buttonStack.addArrangedSubview(openButton)
        buttonStack.addArrangedSubview(watchLaterButton)
        buttonStack.addArrangedSubview(addToQueueButton)
        buttonStack.addArrangedSubview(addToRSSButton)

        view.addSubview(titleLabel)
        view.addSubview(closeButton)
        view.addSubview(headerDivider)
        view.addSubview(spinner)
        view.addSubview(statusLabel)
        view.addSubview(buttonStack)
        view.addSubview(logDivider)
        view.addSubview(logLabel)

        let dividerH = 1.0 / UIScreen.main.scale
        NSLayoutConstraint.activate([
            // Title bar
            titleLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            closeButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            closeButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 30),
            closeButton.heightAnchor.constraint(equalToConstant: 30),

            // Header divider
            headerDivider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            headerDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: dividerH),

            // Spinner — centred in the first-button zone while resolving
            spinner.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 52),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            // Status label (shown during resolution)
            statusLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 8),
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            // Button stack (shown after resolution)
            buttonStack.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 24),
            buttonStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            buttonStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            openButton.heightAnchor.constraint(equalToConstant: 50),
            watchLaterButton.heightAnchor.constraint(equalToConstant: 50),
            addToQueueButton.heightAnchor.constraint(equalToConstant: 50),
            addToRSSButton.heightAnchor.constraint(equalToConstant: 50),

            // Log section divider
            logDivider.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 220),
            logDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            logDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            logDivider.heightAnchor.constraint(equalToConstant: dividerH),

            // Log label
            logLabel.topAnchor.constraint(equalTo: logDivider.bottomAnchor, constant: 8),
            logLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            logLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            logLabel.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -8),
        ])

        spinner.startAnimating()
        openButton.accessibilityIdentifier = "share.open"
        watchLaterButton.accessibilityIdentifier = "share.watchLater"
        addToQueueButton.accessibilityIdentifier = "share.queue"
        addToRSSButton.accessibilityIdentifier = "share.rss"
        closeButton.accessibilityIdentifier = "share.close"
        openButton.addTarget(self, action: #selector(openButtonTapped), for: .touchUpInside)
        watchLaterButton.addTarget(self, action: #selector(watchLaterButtonTapped), for: .touchUpInside)
        addToQueueButton.addTarget(self, action: #selector(addToQueueButtonTapped), for: .touchUpInside)
        addToRSSButton.addTarget(self, action: #selector(addToRSSButtonTapped), for: .touchUpInside)
        closeButton.addTarget(self, action: #selector(closeButtonTapped), for: .touchUpInside)
    }

    private func applySavedAppearance() {
        guard let defaults = UserDefaults(suiteName: ShareIntentInbox.appGroup) else { return }
        if let rawValue = defaults.string(forKey: Self.appearanceKey) {
            switch AppSettings.Appearance(rawValue: rawValue) {
            case .dark, .matrix: overrideUserInterfaceStyle = .dark
            case .light: overrideUserInterfaceStyle = .light
            case .system, nil: overrideUserInterfaceStyle = .unspecified
            }
            return
        }
        guard let rawValue = defaults.string(forKey: Self.legacyAppearanceKey),
              let appearance = AppSettings.ThemeName.migrated(rawValue: rawValue)
        else { return }
        switch appearance {
        case .matrix, .colorWashDark, .spatialDeck, .livingPoster, .prismRooms:
            overrideUserInterfaceStyle = .dark
        case .monochrome, .timeline, .colorWashLight, .signalMap:
            overrideUserInterfaceStyle = .light
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started, !finished else { return }
        started = true
        extractionTask = Task { @MainActor [weak self] in
            await self?.extractAndPrepare()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            extractionTask?.cancel()
        }
    }

    @objc private func closeButtonTapped() {
        iPocketTubeHaptics.shared.perform(.primaryAction)
        finish()
    }

    // MARK: - Explicit share actions

    @objc private func openButtonTapped() {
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

    @objc private func watchLaterButtonTapped() {
        guard case .video(let id) = content,
              submit(.watchLater, value: id) != nil
        else { return }
        markQueued(watchLaterButton, title: String(localized: "Queued for Watch Later"))
        logLabel.text = String(localized: "Open AxrTube to finish saving to Watch Later.")
    }

    @objc private func addToQueueButtonTapped() {
        guard case .video(let id) = content,
              submit(.enqueueVideo, value: id) != nil
        else { return }
        markQueued(addToQueueButton, title: String(localized: "Added to Queue"))
        logLabel.text = String(localized: "Available the next time you open AxrTube.")
    }

    @objc private func addToRSSButtonTapped() {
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

    // MARK: - Input inspection

    private func extractAndPrepare() async {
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

    private func finish() {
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
