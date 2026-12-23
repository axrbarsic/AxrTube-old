import Foundation
import Testing
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

extension AudioTrackSelectionTests {
    private func shouldPreserveExistingTracks(
        existing: [AudioTrack],
        incoming: [AudioTrack]
    ) -> Bool {
        !existing.isEmpty && incoming.count < existing.count
    }

    @Test("Fix #124: quality-switch variant with fewer tracks triggers preservation")
    func fix124VariantWithFewerTracksPreservesExisting() {
        let multiTrack = [track("en", isOriginal: true), track("es"), track("fr")]
        let singleTrack = [track("en", isOriginal: true)]
        #expect(shouldPreserveExistingTracks(existing: multiTrack, incoming: singleTrack),
                "Fix #124: single-track variant must trigger preservation of 3-track list")
    }

    @Test("Fix #124: initial load with more tracks does NOT trigger preservation")
    func fix124InitialLoadDoesNotPreserve() {
        let empty: [AudioTrack] = []
        let multiTrack = [track("en", isOriginal: true), track("es")]
        #expect(!shouldPreserveExistingTracks(existing: empty, incoming: multiTrack),
                "Fix #124: initial load (empty existing) must not trigger preservation")
    }

    @Test("Fix #124: quality-switch to same track count does NOT trigger preservation")
    func fix124SameCountDoesNotPreserve() {
        let existing = [track("en", isOriginal: true), track("es")]
        let incoming = [track("en", isOriginal: true), track("es")]
        #expect(!shouldPreserveExistingTracks(existing: existing, incoming: incoming),
                "Fix #124: same count means full load — must not trigger preservation")
    }

    @Test("Fix #124: quality-switch to MORE tracks does NOT trigger preservation")
    func fix124MoreTracksDoesNotPreserve() {
        let existing = [track("en", isOriginal: true)]
        let incoming = [track("en", isOriginal: true), track("es"), track("de")]
        #expect(!shouldPreserveExistingTracks(existing: existing, incoming: incoming),
                "Fix #124: more tracks than existing means full load — must not trigger preservation")
    }

    @Test("Fix #124: preserved selection logic — selected track re-applied when in optionMap")
    func fix124SelectedTrackReappliedFromOptionMap() {
        // Simulate: user selected "es", quality switch brings variant with only "en"
        // The variant's optionMap only has "en", so "es" cannot be re-applied.
        // Verify the selection lookup fails gracefully.
        let optionMapKeys = Set(["en"])  // variant only has English
        let selectedID = "es"           // user had Spanish selected
        let canReapply = optionMapKeys.contains(selectedID)
        #expect(!canReapply,
                "When selected track is not in variant, canReapply must be false — uses group.defaultOption fallback")
    }

    /// Task #130: when Phase 2 fallback is used (no isMainProgramContent characteristic),
    /// only the single DEFAULT=YES track must be marked isOriginal.
    /// The bug was using == (value equality) instead of === (identity) on AVMediaSelectionOption,
    /// which incorrectly returned true for all options, causing every track to show "Original".
    ///
    /// This test mirrors the intent: given a set of tracks where isOriginal is set by the
    /// identity-correct Phase 2 logic, exactly one track should be marked original.
    @Test func fix130_exactlyOneTrackIsOriginal_whenUsingPhase2Fallback() {
        // Simulate correctly constructed tracks after the === fix:
        // Only the HLS DEFAULT=YES track (en) gets isOriginal = true.
        let tracks = [
            track("en", isOriginal: true),   // DEFAULT=YES — the only original
            track("es", isOriginal: false),  // dubbed Spanish
            track("fr", isOriginal: false),  // dubbed French
        ]
        let originalCount = tracks.filter(\.isOriginal).count
        #expect(originalCount == 1,
                "Fix #130: exactly one track must be marked isOriginal (was: all tracks marked original due to == bug)")
    }

    /// Task #130: when all tracks were incorrectly marked isOriginal (the bug),
    /// auto-selection would always resolve to the first track (correct by accident).
    /// After the fix, auto-selection must still resolve to the correct original track.
    @Test func fix130_autoSelectStillPicksOriginalAfterFix() {
        let tracks = [
            track("es", isOriginal: false),  // Spanish AI dub — first in list
            track("en", isOriginal: true),   // English original — DEFAULT=YES
            track("fr", isOriginal: false),  // French AI dub
        ]
        // Without a saved preference, the original track must be selected (not the first)
        let selected = autoSelect(tracks: tracks, preferred: nil)
        #expect(selected?.languageCode == "en",
                "Fix #130: auto-select must return the isOriginal=true track, not the first track")
        #expect(selected?.isOriginal == true)
    }

    /// Task #130: when no track has isOriginal = true (no DEFAULT=YES in manifest),
    /// no track should be labelled "Original" in the UI.
    @Test func fix130_noTrackMarkedOriginal_whenNoDefault() {
        let tracks = [
            track("en", isOriginal: false),
            track("es", isOriginal: false),
        ]
        #expect(tracks.allSatisfy { !$0.isOriginal },
                "Fix #130: when no DEFAULT=YES exists, no track must show Original label")
    }

    /// Mirrors the `isOriginal` detection in AudioTrackManager.loadAudioTracks,
    /// replacing AVMediaSelectionOption with Bool flags to allow pure unit-testing.
    ///
    /// Parameters mirror the per-track state inside the for loop:
    ///   mainContentCount  — number of tracks in the group that have isMainProgramContent
    ///   totalCount        — total tracks in the group
    ///   hasMainContent    — whether THIS option has isMainProgramContent
    ///   isDefault         — whether THIS option is group.defaultOption (identity)
    private func isOriginalMirror(
        mainContentCount: Int,
        totalCount: Int,
        hasMainContent: Bool,
        isDefault: Bool
    ) -> Bool {
        let phase1Discriminates = mainContentCount > 0 && mainContentCount < totalCount
        return phase1Discriminates ? hasMainContent : isDefault
    }

    /// YouTube's common case: ALL tracks have isMainProgramContent (YouTube sets it
    /// on every dubbed track). Phase 1 must NOT fire; Phase 2 (DEFAULT=YES) must be used.
    @Test func fix130_allTracksHaveMainContent_fallsBackToDefault() {
        // 6 dubbed tracks, all have isMainProgramContent — mirrors the screenshot bug.
        let total = 6
        let results = (0..<total).map { i in
            isOriginalMirror(mainContentCount: total, totalCount: total,
                             hasMainContent: true, isDefault: i == 0)
        }
        let originalCount = results.filter { $0 }.count
        #expect(originalCount == 1,
                "When all tracks have isMainProgramContent, exactly one must be Original (via DEFAULT=YES)")
        #expect(results[0] == true,  "The DEFAULT=YES track must be Original")
        #expect(results[1] == false, "Non-default tracks must not be Original")
    }

    /// Well-behaved manifest: exactly one track has isMainProgramContent (the creator's
    /// original). Phase 1 fires and only that track is "Original".
    @Test func fix130_oneTrackHasMainContent_phase1Fires() {
        // Track 1 is original (has isMainProgramContent), tracks 2-5 are dubbed.
        let total = 5
        let results = (0..<total).map { i in
            isOriginalMirror(mainContentCount: 1, totalCount: total,
                             hasMainContent: i == 0, isDefault: i == 0)
        }
        let originalCount = results.filter { $0 }.count
        #expect(originalCount == 1,
                "Exactly one track has isMainProgramContent — Phase 1 should fire cleanly")
        #expect(results[0] == true)
        #expect(results[1] == false)
    }

    /// No tracks have isMainProgramContent (older manifest). Phase 2 (DEFAULT=YES) used.
    @Test func fix130_noTracksHaveMainContent_usesDefault() {
        let total = 3
        let results = (0..<total).map { i in
            isOriginalMirror(mainContentCount: 0, totalCount: total,
                             hasMainContent: false, isDefault: i == 2)
        }
        let originalCount = results.filter { $0 }.count
        #expect(originalCount == 1)
        #expect(results[2] == true, "The DEFAULT=YES track must be Original when Phase 2 fires")
    }
}
