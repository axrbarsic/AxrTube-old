import AVFoundation
import Foundation
import Testing
@testable import iPocketTube
@testable import iPocketTubeCore

@Suite("AirPlay interruption and output ownership")
struct AirPlayInterruptionContractTests {
    @Test func configChangeToSpeakerBeforeBeganKeepsPriorReceiverPrivateAndBound() {
        var state = AudioInterruptionStateMachine()
        state.selectedItem()
        state.observeExternalOutput(port: "last-TV")
        state.observeExternalOutput(port: nil)
        #expect(!state.allowsAutomaticPlayback)
        _ = state.sourceBegan(.systemInterruption, wasPlaying: false)
        _ = state.sourceEnded(.systemInterruption, shouldResume: true)
        let speakerWasAuthorized = state.authorizePendingResume(generation: state.generation, externalPort: nil)
        #expect(!speakerWasAuthorized)
        let otherTVWasAuthorized = state.authorizePendingResume(generation: state.generation, externalPort: "other-TV")
        #expect(!otherTVWasAuthorized)
        let sameTVWasAuthorized = state.authorizePendingResume(generation: state.generation, externalPort: "last-TV")
        #expect(sameTVWasAuthorized)

        state.selectedItem()
        state.noteExternalRouteLoss(port: nil)
        _ = state.sourceBegan(.systemInterruption, wasPlaying: true)
        _ = state.sourceEnded(.systemInterruption, shouldResume: true)
        let unknownTVWasAuthorized = state.authorizePendingResume(generation: state.generation, externalPort: "unidentified-TV")
        #expect(!unknownTVWasAuthorized)
    }

    @Test func realEndCannotMoveTVAudioToSpeakerOrAnotherReceiver() {
        var state = AudioInterruptionStateMachine()
        state.selectedItem()
        _ = state.sourceBegan(.systemInterruption, wasPlaying: true)
        state.noteExternalRouteLoss(port: "tv-A")
        // No later system callback may replace the interrupted receiver's identity.
        state.noteExternalRouteLoss(port: "tv-B")
        #expect(state.sourceEnded(.systemInterruption, shouldResume: true) == .rebuildGraphAndResume)
        let generation = state.generation
        let speakerMayRestart = state.authorizePendingResume(generation: generation, externalPort: nil)
        #expect(!speakerMayRestart)
        let otherTVMayRestart = state.authorizePendingResume(generation: generation, externalPort: "tv-B")
        #expect(!otherTVMayRestart)
        #expect(!state.allowsAutomaticPlayback)
        #expect(state.pendingSystemResume)
        let sameTVMayRestart = state.authorizePendingResume(generation: generation, externalPort: "tv-A")
        #expect(sameTVMayRestart)
        #expect(state.allowsAutomaticPlayback)
        let didComplete = state.completePendingResume(generation: generation)
        #expect(didComplete)
        let completedTwice = state.completePendingResume(generation: generation)
        #expect(!completedTwice)
    }

    @Test func externalSystemDeclineAndUserPauseRemainAuthoritative() {
        var state = AudioInterruptionStateMachine()
        state.selectedItem()
        _ = state.sourceBegan(.systemInterruption, wasPlaying: true)
        state.noteExternalRouteLoss(port: nil)
        #expect(state.sourceEnded(.systemInterruption, shouldResume: false) == .stayPaused)
        let deniedEndRestarted = state.authorizePendingResume(generation: state.generation, externalPort: "tv")
        #expect(!deniedEndRestarted)
        #expect(!state.allowsAutomaticPlayback)
        _ = state.userRequestedPlay()
        #expect(state.allowsAutomaticPlayback)
        _ = state.sourceBegan(.systemInterruption, wasPlaying: true)
        state.noteExternalRouteLoss(port: "tv")
        _ = state.sourceEnded(.systemInterruption, shouldResume: true)
        let old = state.generation
        state.userPaused()
        let staleEndRestarted = state.authorizePendingResume(generation: old, externalPort: "tv")
        #expect(!staleEndRestarted)
    }

    #if canImport(UIKit)
    @MainActor private func makePlayer() -> PlaybackViewModel {
        let vm = PlaybackViewModel()
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        _ = vm.nowPlayingSourceState.activate(itemKey: "airplay-test")
        vm.audioInterruptionState.selectedItem()
        vm.engine.noteAdvancing()
        return vm
    }

    @Test @MainActor func routeNoiseAfterTVLossCannotImpersonateSystemEnd() {
        let vm = makePlayer()
        var activations = 0
        vm.audioSessionActivator = { _ in activations += 1; return true }
        vm.handleAudioRouteChange(reason: .oldDeviceUnavailable, previousAirPlayPort: "absent-test-tv")
        vm.handleAudioInterruption(type: .began, reason: AVAudioSession.InterruptionReason.routeDisconnected.rawValue)
        for reason: AVAudioSession.RouteChangeReason in [.routeConfigurationChange, .wakeFromSleep, .newDeviceAvailable] {
            vm.handleAudioRouteChange(reason: reason)
            #expect(vm.isHandlingAudioInterruption)
            #expect(!vm.audioInterruptionState.pendingSystemResume)
            #expect(activations == 0)
        }
        vm.handleAudioInterruption(type: .ended, options: [.shouldResume])
        #expect(!vm.isHandlingAudioInterruption)
        #expect(vm.audioInterruptionState.pendingSystemResume)
        let grantedGeneration = vm.audioInterruptionGeneration
        vm.handleAudioRouteChange(reason: .oldDeviceUnavailable, previousAirPlayPort: "absent-test-tv")
        #expect(vm.audioInterruptionGeneration == grantedGeneration)
        #expect(vm.audioInterruptionState.pendingSystemResume)
        #expect(!vm.audioInterruptionState.mayResumeOnOutput(externalPort: nil))
        #expect(!vm.audioInterruptionState.mayResumeOnOutput(externalPort: "other-test-tv"))
        #expect(vm.audioInterruptionResumeTask == nil)
        #expect(!vm.isPlaying)
        #expect(activations == 0)
        vm.handleAudioRouteChange(reason: .noSuitableRouteForCategory, previousAirPlayPort: "absent-test-tv")
        #expect(!vm.audioInterruptionState.pendingSystemResume)
    }

    @Test @MainActor func singleManualPlayActivatesExactlyOnceAndReleasesExternalHold() {
        let vm = makePlayer()
        vm.audioInterruptionState.noteExternalRouteLoss(port: "absent-test-tv")
        var activations = 0
        vm.audioSessionActivator = { _ in activations += 1; return activations == 1 }
        vm.performUserPlay(reason: "test explicit local Play")
        #expect(activations == 1)
        #expect(vm.audioInterruptionState.allowsAutomaticPlayback)
        #expect(vm.isPlaying)
        vm.performUserPause(reason: "test teardown")
    }

    @Test @MainActor func pendingSurvivesSuccessfulActivationButRejectedStart() async {
        let vm = makePlayer()
        vm.audioInterruptionRetryDelays = [.zero]
        var pendingAtActivation = [Bool]()
        vm.audioSessionActivator = { [weak vm] _ in
            guard let vm else { return false }
            pendingAtActivation.append(vm.audioInterruptionState.pendingSystemResume)
            // A transient transport owner can reject the start even after iOS
            // accepts activation. The next attempt must still own this resume.
            vm.remotePauseClassificationID = pendingAtActivation.count == 1 ? UUID() : nil
            return true
        }
        vm.handleAudioInterruption(type: .began)
        vm.handleAudioInterruption(type: .ended, options: [.shouldResume])
        await vm.audioInterruptionResumeTask?.value
        #expect(pendingAtActivation == [true, true])
        #expect(vm.audioInterruptionResumeCount == 1)
        #expect(!vm.audioInterruptionState.pendingSystemResume)
        vm.performUserPause(reason: "test teardown")
    }

    @Test @MainActor func onePausedSampleDoesNotReplaceExternalItem() throws {
        let vm = makePlayer()
        let original = try #require(vm.player.currentItem)
        #expect(vm.player.rate == 0)
        vm.verifyAudioRecovery(reason: "test negotiation", token: vm.audioInterruptionGeneration,
                               checkedItem: original, hadExternalRoute: true)
        #expect(vm.player.currentItem === original)
        #expect(vm.lastAudioGraphRepairGeneration == nil)
        #expect(vm.isPlaying)
    }
    #endif
}
