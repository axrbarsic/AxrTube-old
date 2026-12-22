#if os(iOS)
import SwiftUI
import UIKit
import iPocketTubeCore
import OSLog

private let landscapeLog = Logger(subsystem: "com.void.ipockettube.app", category: "Orientation")

// MARK: - Full-screen player requests

struct PlayerCoverRequest {
    enum ID: Equatable {
        case native(UUID)
        case embedded(ObjectIdentifier)
    }

    let id: ID
    let video: Video
}

@MainActor
protocol FullScreenPlayerDismissible: AnyObject {
    var dismissPlayerAction: (() -> Void)? { get set }
    var playerCoverRequest: PlayerCoverRequest? { get }
    func playerCoverDidDismiss(_ id: PlayerCoverRequest.ID)
}

extension PlayerStateStore: FullScreenPlayerDismissible {
    var playerCoverRequest: PlayerCoverRequest? {
        guard let fullScreenRequestID, let currentVideo else { return nil }
        return PlayerCoverRequest(id: .native(fullScreenRequestID), video: currentVideo)
    }

    func playerCoverDidDismiss(_ id: PlayerCoverRequest.ID) {
        guard id == playerCoverRequest?.id else { return }
        minimize()
    }
}

extension TOSPlayerStateStore: FullScreenPlayerDismissible {
    var playerCoverRequest: PlayerCoverRequest? {
        guard presentation == .fullScreen, let vm, let currentVideo else { return nil }
        return PlayerCoverRequest(id: .embedded(ObjectIdentifier(vm)), video: currentVideo)
    }

    func playerCoverDidDismiss(_ id: PlayerCoverRequest.ID) {
        guard id == playerCoverRequest?.id else { return }
        minimize()
    }
}

// MARK: - UIKit hosts

/// UIKit consults this controller for orientations while the watch page is shown.
final class LandscapeAwareHostingController: UIHostingController<AnyView> {
    var onDismiss: (() -> Void)?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        OrientationManager.shared.playerIsActive ? .allButUpsideDown : .portrait
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { onDismiss?() }
    }
}

private final class LandscapePresentationAnchor: UIView {
    var didAttachToWindow: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { didAttachToWindow?() }
    }
}

// MARK: - landscapePlayerCover modifier

extension View {
    /// Uses a UIKit hosting controller so the player can rotate independently.
    func landscapePlayerCover<Content: View>(
        request: PlayerCoverRequest?,
        dismissStore: any FullScreenPlayerDismissible,
        @ViewBuilder content: @escaping (PlayerCoverRequest) -> Content
    ) -> some View {
        self.background(
            LandscapePresenter(request: request, dismissStore: dismissStore, content: { AnyView(content($0)) })
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
    }
}

private struct LandscapePresenter: UIViewControllerRepresentable {
    // Observed by SwiftUI; the coordinator also reads the live value at transition time.
    let request: PlayerCoverRequest?
    let dismissStore: any FullScreenPlayerDismissible
    let content: (PlayerCoverRequest) -> AnyView

    @Environment(SettingsStore.self) private var store
    @Environment(AuthService.self) private var authService
    @Environment(PlayerStateStore.self) private var playerState
    @Environment(PlayerRouter.self) private var playerRouter
    @Environment(VideoDownloadService.self) private var downloadService
    @Environment(AudioDownloadService.self) private var audioDownloadService
    @Environment(TOSPlayerStateStore.self) private var tosState

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func interfaceStyle(_ appearance: AppSettings.Appearance) -> UIUserInterfaceStyle {
        switch appearance {
        case .system: .unspecified
        case .dark, .matrix: .dark
        case .light: .light
        }
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        let anchor = LandscapePresentationAnchor()
        anchor.backgroundColor = .clear
        anchor.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        anchor.didAttachToWindow = { [weak coordinator] in coordinator?.requestSync() }
        coordinator.anchor = anchor
        vc.view = anchor
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.interfaceStyle = Self.interfaceStyle(store.settings.appearance)
        coordinator.dismissStore = dismissStore
        // The new UIHostingController does not inherit SwiftUI environment values.
        let capturedStore = store
        let capturedAuth = authService
        let capturedPlayerState = playerState
        let capturedPlayerRouter = playerRouter
        let capturedTosState = tosState
        let capturedDownloadService = downloadService
        let capturedAudioDownloadService = audioDownloadService
        coordinator.contentBuilder = { [content] request in
            AnyView(
                AppearanceRoot(store: capturedStore) { content(request) }
                    .environment(capturedStore)
                    .environment(capturedAuth)
                    .environment(capturedPlayerState)
                    .environment(capturedPlayerRouter)
                    .environment(capturedTosState)
                    .environment(capturedDownloadService)
                    .environment(capturedAudioDownloadService)
            )
        }
        if request != nil || coordinator.hostedVC != nil {
            coordinator.requestSync()
        }
    }

    @MainActor
    final class Coordinator {
        private enum Transition { case presenting, dismissing }
        weak var anchor: LandscapePresentationAnchor?
        weak var dismissStore: (any FullScreenPlayerDismissible)?
        var contentBuilder: ((PlayerCoverRequest) -> AnyView)?
        private(set) var hostedVC: LandscapeAwareHostingController?
        var interfaceStyle: UIUserInterfaceStyle = .unspecified {
            didSet { hostedVC?.overrideUserInterfaceStyle = interfaceStyle }
        }

        private var hostedRequestID: PlayerCoverRequest.ID?
        private var transition: Transition?
        private var dismissRequested = false
        private var syncScheduled = false
        private var waitingForUIKit = false

        // Use a new turn, not a fixed delay: UIKit cannot present or dismiss
        // inside SwiftUI's layout pass. Sync again after transitions/attachment.
        func requestSync() {
            guard !syncScheduled else { return }
            syncScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncScheduled = false
                self.sync()
            }
        }

        private func sync() {
            guard transition == nil, let dismissStore else { return }
            let request = dismissStore.playerCoverRequest
            if let hostedVC {
                if hostedVC.isBeingDismissed { return }
                guard hostedVC.presentingViewController != nil else {
                    finishDismissal(of: hostedVC, reportToStore: true)
                    return
                }
                // The native request ID is stable across queue advances, so
                // item changes do not rehost the watch page or its AVPlayerLayer.
                if dismissRequested || hostedRequestID != request?.id {
                    dismiss(hostedVC)
                }
                return
            }

            guard let request, let contentBuilder, let root = anchor?.window?.rootViewController else { return }
            var top = root
            while let presented = top.presentedViewController {
                if presented.isBeingDismissed {
                    syncAfterTransition(of: presented)
                    return
                }
                top = presented
            }
            if top.isBeingPresented || top.isBeingDismissed {
                syncAfterTransition(of: top)
                return
            }
            guard top.viewIfLoaded?.window != nil else { return }

            let host = LandscapeAwareHostingController(rootView: contentBuilder(request))
            host.modalPresentationStyle = .fullScreen
            host.overrideUserInterfaceStyle = interfaceStyle
            host.view.backgroundColor = .black
            host.onDismiss = { [weak self, weak host] in
                guard let self, let host, self.transition != .dismissing else { return }
                self.finishDismissal(of: host, reportToStore: true)
            }
            hostedVC = host
            hostedRequestID = request.id
            transition = .presenting
            // The underlying representable may be off-window until this host is
            // dismissed. The store can still explicitly dismiss this exact host.
            dismissStore.dismissPlayerAction = { [weak self, weak host] in
                guard let self, let host, self.hostedVC === host else { return }
                self.dismissRequested = true
                self.requestSync()
            }
            landscapeLog.notice("[LandscapePresenter] presenting watch page")
            top.present(host, animated: false) { [weak self, weak host] in
                guard let self, let host, self.hostedVC === host else { return }
                self.transition = nil
                self.requestSync()
            }
        }

        private func syncAfterTransition(of controller: UIViewController) {
            guard !waitingForUIKit, let coordinator = controller.transitionCoordinator else { return }
            waitingForUIKit = true
            if !coordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in
                self?.waitingForUIKit = false
                self?.requestSync()
            }) {
                waitingForUIKit = false
            }
        }

        private func dismiss(_ host: LandscapeAwareHostingController) {
            transition = .dismissing
            host.dismiss(animated: false) { [weak self, weak host] in
                guard let self, let host else { return }
                self.finishDismissal(of: host, reportToStore: false)
            }
        }

        private func finishDismissal(of host: LandscapeAwareHostingController, reportToStore: Bool) {
            guard hostedVC === host else { return }
            let notifyStore = reportToStore && !dismissRequested
            let dismissedID = hostedRequestID
            hostedVC = nil
            hostedRequestID = nil
            transition = nil
            dismissRequested = false
            dismissStore?.dismissPlayerAction = nil
            if notifyStore, let dismissedID {
                dismissStore?.playerCoverDidDismiss(dismissedID)
            }
            requestSync()
        }
    }
}

/// Applies the app appearance inside the separately presented hosting controller.
private struct AppearanceRoot<Content: View>: View {
    let store: SettingsStore
    @ViewBuilder let content: () -> Content

    var body: some View {
        content().preferredColorScheme(store.settings.appearance.colorScheme)
    }
}
#endif
