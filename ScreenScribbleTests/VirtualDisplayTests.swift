import CoreGraphics
import Foundation
import Testing
@testable import ScreenScribble

struct VirtualDisplayTests {
    @Test(arguments: VirtualDisplayPreset.allCases)
    func `all presets are exact 16:9 with 2x HiDPI backing`(preset: VirtualDisplayPreset) {
        #expect(preset.logicalWidth * 9 == preset.logicalHeight * 16)
        #expect(preset.backingWidth == preset.logicalWidth * 2)
        #expect(preset.backingHeight == preset.logicalHeight * 2)
        #expect(abs(preset.aspectRatio - (16.0 / 9.0)) < 0.0001)
        #expect(preset.refreshRate == 60.0)
    }

    @Test func `1080p preset has 4K backing dimensions`() {
        let preset = VirtualDisplayPreset.fhd1080
        #expect(preset.logicalWidth == 1920)
        #expect(preset.logicalHeight == 1080)
        #expect(preset.backingWidth == 3840)
        #expect(preset.backingHeight == 2160)
    }

    @Test func `selectBestMode prefers exact 2x HiDPI mode over 1x mode`() {
        let candidates = [
            VirtualDisplayModeCandidate(index: 0, width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
            VirtualDisplayModeCandidate(index: 1, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30),
            VirtualDisplayModeCandidate(index: 2, width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
            VirtualDisplayModeCandidate(index: 3, width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
        ]

        let selected = VirtualDisplayManager.selectBestMode(from: candidates, for: .fhd1080)
        #expect(selected?.index == 2)
        #expect(selected?.isHiDPI == true)
    }

    @Test func `selectBestMode falls back cleanly when exact 2x is unavailable`() {
        let candidates = [
            VirtualDisplayModeCandidate(index: 0, width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refreshRate: 60),
            VirtualDisplayModeCandidate(index: 1, width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
        ]

        let selected = VirtualDisplayManager.selectBestMode(from: candidates, for: .hd720)
        #expect(selected?.index == 0)
    }

    @Test func `selectTargetDisplayID prefers built-in display and excludes virtual display`() {
        let builtInID: CGDirectDisplayID = 1
        let externalID: CGDirectDisplayID = 2
        let virtualID: CGDirectDisplayID = 99

        let chosen = VirtualDisplayManager.selectTargetDisplayID(
            onlineIDs: [externalID, virtualID, builtInID],
            builtInPredicate: { $0 == builtInID },
            mainDisplayID: externalID,
            excluding: virtualID
        )
        #expect(chosen == builtInID)
    }

    @Test func `selectTargetDisplayID falls back to main display when no built-in display exists`() {
        let external1: CGDirectDisplayID = 10
        let external2: CGDirectDisplayID = 20
        let virtualID: CGDirectDisplayID = 99

        let chosen = VirtualDisplayManager.selectTargetDisplayID(
            onlineIDs: [external1, external2, virtualID],
            builtInPredicate: { _ in false },
            mainDisplayID: external2,
            excluding: virtualID
        )
        #expect(chosen == external2)
    }

    @Test @MainActor func `virtual display preferences persist in SessionState`() {
        let suiteName = "com.screenscribble.tests.virtualdisplay.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = SessionState(defaults: defaults)
        #expect(state.virtualDisplayPreset == .fhd1080)
        #expect(state.virtualDisplayAutoMirror == true)

        state.virtualDisplayPreset = .hd720
        state.virtualDisplayAutoMirror = false

        let reloaded = SessionState(defaults: defaults)
        #expect(reloaded.virtualDisplayPreset == .hd720)
        #expect(reloaded.virtualDisplayAutoMirror == false)
    }
}
