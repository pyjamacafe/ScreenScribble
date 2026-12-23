import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Orchestrates per-display CanvasPanels (only on user-enabled displays), the opt-in floating Liquid Glass
/// ToolbarPanel, the independent KeyCastr-style KeystrokeHUDPanel, global hotkeys, and zero-CPU idle sleep.
@MainActor
final class OverlayWindowManager {
    enum HotkeyID {
        static let toggleOverlay: UInt32 = 1
        static let toggleKeystrokes: UInt32 = 2
        static let toggleCamera: UInt32 = 3
        static let cycleCameraPosition: UInt32 = 4
        static let toggleRecording: UInt32 = 5
        static let toggleAppEnabled: UInt32 = 6

        static let toolIDs: [UInt32] = [
            toggleOverlay,
            toggleKeystrokes,
            toggleCamera,
            cycleCameraPosition,
            toggleRecording
        ]
    }

    let state: SessionState
    let keystrokeMonitor = KeystrokeMonitor()
    let keystrokeStore = KeystrokeHUDStore()
    let cameraCaptureManager = CameraCaptureManager()

    private let hotkeyManager = HotkeyManager()

    var registeredGlobalHotkeyIDs: Set<UInt32> {
        hotkeyManager.registeredIDs
    }

    private var canvasPanels: [CGDirectDisplayID: (panel: CanvasPanel, view: AnnotationCanvasView)] = [:]
    private var boardBackdropPanels: [CGDirectDisplayID: BoardBackdropPanel] = [:]
    private var toolbarPanel: ToolbarPanel?
    private var keystrokeHUDPanel: KeystrokeHUDPanel?
    private var cameraOverlayPanels: [String: CameraOverlayPanel] = [:]
    private var lastAppliedCameraProfiles: [String: CameraDeviceProfile] = [:]
    private var isSyncingCameraOverlay: Bool = false
    private var needsCameraOverlayResync: Bool = false
    private var pendingCameraResyncPrompt: Bool = false
    private var isSyncingCameraWithoutPrompt: Bool = false
    private var cameraHoverMouseMonitor: Any?
    private var cameraHoverLocalMouseMonitor: Any?
    private var cameraHoverFlagsMonitor: Any?
    private var cameraHoverLocalFlagsMonitor: Any?
    private var lastOptionKeyHeld: Bool = false
    private var lastCameraHoverEvalTime: CFTimeInterval = 0
    private var isCameraHoverFlushPending: Bool = false
    private var cameraHoverTimer: DispatchSourceTimer?
    private static let cameraHoverCoalesceInterval: CFTimeInterval = 1.0 / 30.0
    private var hudOrderOutTask: Task<Void, Never>?
    private weak var cachedHUDTargetScreen: NSScreen?
    private var lastActiveDisplayID: CGDirectDisplayID?
    /// [v2 contract] Set by `AppController` while a recording is active; toolbar (when `recordingHideToolbar`)
    /// and other chrome panels created while `true` must use `sharingType = .none`.
    var excludeChromeFromCapture: Bool = false {
        didSet {
            guard excludeChromeFromCapture != oldValue else { return }
            applyChromeCaptureExclusion()
        }
    }

    /// [v2 contract] Fired after a chrome window (e.g. `ToolbarPanel`) is created/ordered in, so an active
    /// recording can refresh its `SCContentFilter`.
    var onChromeWindowsChanged: (() -> Void)?

    private var screenObserver: NSObjectProtocol?
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?
    private var isMenuTracking: Bool = false
    private var isRecorderSuspendingGlobalHotkeys: Bool = false
    private var isUtilitySuspendingGlobalHotkeys: Bool = false
    private var areGlobalHotkeysSuspended: Bool {
        isRecorderSuspendingGlobalHotkeys || isUtilitySuspendingGlobalHotkeys
    }
    private var pendingCursorWorkItems: [DispatchWorkItem] = []
    private var activeBoardSceneIndex: Int = -1
    private var focusGlobalMouseMonitor: Any?
    private var lastGlobalFocusDispatchTime: CFTimeInterval = 0
    private var wasPointerOverNonCanvasChrome: Bool = false
    private var lastGlobalCursorRefreshTime: CFTimeInterval = 0
    private var pendingGlobalFocusPoint: (point: NSPoint, timestamp: TimeInterval, isStylus: Bool)?
    private var pendingGlobalFocusFlush: DispatchWorkItem?
    private static let focusCoalesceInterval: CFTimeInterval = 1.0 / 60.0
    private var currentWhiteboardSessionFileName: String?
    private var pendingWhiteboardAutoSave: DispatchWorkItem?
    /// H5: monotonic manager-level board generation. Bumped whenever ANY canvas's `boardContentGeneration`
    /// changes (independent of the currently displayed `boardMode`), when board scenes change, or when a
    /// display holding board content is retired. `.wb` auto-save is dirty while it differs from
    /// `persistedBoardGeneration`, which only advances after a CONFIRMED successful write.
    private var boardMutationGeneration: UInt64 = 0
    private var persistedBoardGeneration: UInt64 = 0
    private var observedBoardContentGenerations: [CGDirectDisplayID: (view: ObjectIdentifier, generation: UInt64)] = [:]
    private var hasPersistedCurrentWhiteboardSession: Bool = false
    /// Writes a `.wb` snapshot to disk (runs on `autoSaveQueue`). Injectable for tests.
    var whiteboardSnapshotWriter: @Sendable (WhiteboardWBExporter.WBSnapshot, URL) -> Bool = { snapshot, url in
        WhiteboardWBExporter.writeWBFile(snapshot: snapshot, to: url)
    }
    private let autoSaveQueue = DispatchQueue(label: "com.demorig.whiteboard.autosave", qos: .utility)

    init(state: SessionState) {
        self.state = state
        wireStateCallbacks()
        observeScreenChanges()
        observeMenuTracking()
        observeSystemAppearanceChanges()
        observeRecordingHideToolbar()
        reconcileActiveGlobalHotkeys()
        if state.isAppEnabled {
            syncKeystrokes(promptIfNeeded: false)
            syncCameraOverlay(promptIfNeeded: false)
        }
    }

    isolated deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let menuBeginObserver {
            NotificationCenter.default.removeObserver(menuBeginObserver)
        }
        if let menuEndObserver {
            NotificationCenter.default.removeObserver(menuEndObserver)
        }
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        stopFocusGlobalMouseMonitor()
        stopCameraHoverMonitors()
        pendingWhiteboardAutoSave?.cancel()
        pendingWhiteboardAutoSave = nil
        hudOrderOutTask?.cancel()
        hudOrderOutTask = nil
        cancelPendingCursorWorkItems()
        keystrokeMonitor.stop()
        hotkeyManager.unregisterAll()
    }

    // MARK: - Wiring

    private func wireStateCallbacks() {
        state.onToggleOverlay = { [weak self] in self?.toggleOverlay() }
        state.onShowOverlay = { [weak self] in self?.showOverlay() }
        state.onHideOverlay = { [weak self] in self?.hideOverlay(suppressAutoClear: false) }
        state.onClearCanvas = { [weak self] in self?.clearAllCanvases() }
        state.onClearWhiteboard = { [weak self] in self?.clearWhiteboard(recordUndo: false) }
        state.onSaveWhiteboardPDF = { [weak self] in _ = self?.saveWhiteboardAsPDF() }
        state.onCaptureBoardScene = { [weak self] in self?.captureBoardScene() }
        state.onNavigateToBoardScene = { [weak self] id in self?.navigateToBoardScene(id: id) }
        state.onDeleteBoardScene = { [weak self] id in self?.deleteBoardScene(id: id) }
        state.onUndo = { [weak self] in self?.undoActiveCanvas() }
        state.onRedo = { [weak self] in self?.redoActiveCanvas() }
        state.onToolbarVisibilityChanged = { [weak self] in self?.syncToolbarVisibility() }
        state.onToolOrBoardChanged = { [weak self] in self?.syncAllCanvases() }
        state.onVisualConfigChanged = { [weak self] in self?.syncVisualConfig() }
        state.onFocusConfigChanged = { [weak self] in self?.syncFocusAppearanceOnly() }
        state.onDisplaySelectionChanged = { [weak self] in self?.handleDisplaySelectionChanged() }
        state.onKeystrokesConfigChanged = { [weak self] in self?.syncKeystrokes(promptIfNeeded: true) }
        state.onCameraConfigChanged = { [weak self] in self?.syncCameraOverlay(promptIfNeeded: true) }
        state.onCameraAppearanceChanged = { [weak self] in self?.applyCameraProfilesWithoutDiscovery() }
        state.onCameraPositionChanged = { [weak self] cameraID, animated in
            guard let self else { return }
            if let cameraID {
                self.cameraOverlayPanels[cameraID]?.clearTuckState()
                self.cameraOverlayPanels[cameraID]?.clearFullScreenState()
            } else {
                for panel in self.cameraOverlayPanels.values {
                    panel.clearTuckState()
                    panel.clearFullScreenState()
                }
            }
            self.updateCameraPanelPlacement(for: cameraID, animated: animated)
            self.evaluateCameraHoverState()
            self.applyCameraZOrder()
        }
        state.onSuspendGlobalHotkeys = { [weak self] suspended in
            guard let self else { return }
            let wasSuspended = self.areGlobalHotkeysSuspended
            guard self.isRecorderSuspendingGlobalHotkeys != suspended else { return }
            self.isRecorderSuspendingGlobalHotkeys = suspended
            self.reconcileGlobalHotkeySuspension(wasSuspended: wasSuspended)
        }
        // M5: every hotkey-related change reconciles the whole Carbon registration set atomically
        // (unregister all -> register all from the CURRENT `state.shortcuts`). Registering changed
        // bindings one-by-one collided with not-yet-unregistered old bindings (`eventHotKeyExistsErr`)
        // when shortcuts were swapped or reset, leaving primary global hotkeys dead.
        state.onAppEnabledChanged = { [weak self] enabled in
            guard let self else { return }
            self.reconcileActiveGlobalHotkeys()
            if !enabled {
                self.hideOverlay(suppressAutoClear: true)
            }
            self.syncKeystrokes(promptIfNeeded: false)
            self.syncCameraOverlay(promptIfNeeded: false)
        }
        state.onAppEnabledHotkeyChanged = { [weak self] _ in
            self?.reconcileActiveGlobalHotkeys()
        }
        state.onHotkeyChanged = { [weak self] _ in
            self?.reconcileActiveGlobalHotkeys()
        }
        state.onKeystrokesHotkeyChanged = { [weak self] _ in
            self?.reconcileActiveGlobalHotkeys()
        }
        state.onCameraHotkeyChanged = { [weak self] _ in
            self?.reconcileActiveGlobalHotkeys()
        }
        state.onCameraCyclePositionHotkeyChanged = { [weak self] _ in
            self?.reconcileActiveGlobalHotkeys()
        }
        state.onRecordingHotkeyChanged = { [weak self] _ in
            self?.reconcileActiveGlobalHotkeys()
        }
        keystrokeStore.onEntriesChanged = { [weak self] in
            self?.syncKeystrokeHUDPanel()
        }
        cameraCaptureManager.onDevicesChanged = { [weak self] in
            guard let self else { return }
            self.state.rememberCameraNames(self.cameraCaptureManager.availableDevices)
            guard self.state.showCameraOverlay else { return }
            self.syncCameraOverlay(promptIfNeeded: false)
        }
    }

    /// Suspends or resumes Carbon global hotkeys on behalf of an independent utility (such as
    /// Keyboard Cleaning Mode) without colliding with shortcut-recorder suspension.
    func setUtilityGlobalHotkeysSuspended(_ suspended: Bool) {
        let wasSuspended = areGlobalHotkeysSuspended
        guard isUtilitySuspendingGlobalHotkeys != suspended else { return }
        isUtilitySuspendingGlobalHotkeys = suspended
        reconcileGlobalHotkeySuspension(wasSuspended: wasSuspended)
    }

    private func reconcileGlobalHotkeySuspension(wasSuspended: Bool) {
        let isNowSuspended = areGlobalHotkeysSuspended
        guard wasSuspended != isNowSuspended else { return }
        reconcileActiveGlobalHotkeys()
    }

    /// Atomically rebuilds the Carbon global hotkey set from the current `state.shortcuts`:
    /// unregisters EVERY active binding first, then registers the master Activate/Deactivate hotkey
    /// plus (when tools are enabled) all tool hotkeys. Suspension (shortcut recorder / Keyboard
    /// Cleaning Mode) leaves everything unregistered.
    func reconcileActiveGlobalHotkeys() {
        hotkeyManager.unregisterAll()
        guard !areGlobalHotkeysSuspended else { return }
        registerAppEnabledHotkey()
        if state.isAppEnabled {
            registerToolGlobalHotkeys()
        }
    }

    private func registerAppEnabledHotkey() {
        let resolvedShortcut = state.shortcut(for: .toggleAppEnabled)
        hotkeyManager.register(id: HotkeyID.toggleAppEnabled, shortcut: resolvedShortcut) { [weak self] in
            DiagnosticLogger.shared.log("hotkey", "toggleAppEnabled", details: "shortcut=\(resolvedShortcut.displayString)")
            self?.state.toggleAppEnabled()
        }
    }

    private func registerToolGlobalHotkeys() {
        let overlayShortcut = state.shortcut(for: .toggleOverlay)
        hotkeyManager.register(id: HotkeyID.toggleOverlay, shortcut: overlayShortcut) { [weak self] in
            DiagnosticLogger.shared.log("hotkey", "toggleOverlay", details: "shortcut=\(overlayShortcut.displayString)")
            self?.toggleOverlay()
        }
        let ksShortcut = state.shortcut(for: .toggleKeystrokes)
        hotkeyManager.register(id: HotkeyID.toggleKeystrokes, shortcut: ksShortcut) { [weak self] in
            DiagnosticLogger.shared.log("hotkey", "toggleKeystrokes", details: "shortcut=\(ksShortcut.displayString)")
            self?.state.toggleKeystrokes()
        }
        let camShortcut = state.shortcut(for: .toggleCamera)
        hotkeyManager.register(id: HotkeyID.toggleCamera, shortcut: camShortcut) { [weak self] in
            DiagnosticLogger.shared.log("hotkey", "toggleCamera", details: "shortcut=\(camShortcut.displayString)")
            self?.state.toggleCameraOverlay()
        }
        let camCycleShortcut = state.shortcut(for: .cycleCameraPosition)
        hotkeyManager.register(id: HotkeyID.cycleCameraPosition, shortcut: camCycleShortcut) { [weak self] in
            DiagnosticLogger.shared.log("hotkey", "cycleCameraPosition", details: "shortcut=\(camCycleShortcut.displayString)")
            self?.state.cycleAllCameraPositions()
        }
        let recShortcut = state.shortcut(for: .toggleRecording)
        hotkeyManager.register(id: HotkeyID.toggleRecording, shortcut: recShortcut) { [weak self] in
            DiagnosticLogger.shared.log("hotkey", "toggleRecording", details: "shortcut=\(recShortcut.displayString)")
            self?.state.toggleRecording()
        }
    }

    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                DisplayInfo.invalidateCache()
                self?.handleDisplaySelectionChanged()
            }
        }
    }

    private func observeSystemAppearanceChanges() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.state.refreshSystemAppearance()
            }
        }
    }

    /// Temporarily yields mouse/cursor tracking on full-screen `CanvasPanel`s while any macOS menu
    /// (Menu Bar dropdown or context menu) is open so menu navigation stays smooth and never fights the cursor.
    private func observeMenuTracking() {
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMenuTrackingChanged(active: true)
            }
        }
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMenuTrackingChanged(active: false)
            }
        }
    }

    private func handleMenuTrackingChanged(active: Bool) {
        guard isMenuTracking != active else { return }
        isMenuTracking = active
        // M6: AppKit suppresses `.flagsChanged` monitors while an NSMenu is tracking, so an Option
        // release during a camera context menu / status-bar menu is never observed. Re-sample the
        // live modifier state when tracking ends — regardless of annotation visibility — so cameras
        // never stay mouse-interactive with a stale `lastOptionKeyHeld`.
        if !active, state.showCameraOverlay {
            evaluateCameraHoverState()
        }
        guard state.isOverlayVisible else { return }

        if active {
            cancelPendingCursorWorkItems()
            stopFocusGlobalMouseMonitor()
            for entry in canvasPanels.values {
                entry.view.setMenuTrackingPaused(true)
                entry.panel.ignoresMouseEvents = true
            }
            NSCursor.arrow.set()
        } else {
            for entry in canvasPanels.values {
                entry.panel.ignoresMouseEvents = false
                entry.view.setMenuTrackingPaused(false)
            }
            let hasTitledKeyWindow = NSApplication.shared.keyWindow.map {
                $0.styleMask.contains(.titled) && !($0 is CanvasPanel)
            } ?? false
            if !hasTitledKeyWindow, let preferred = preferredCanvasEntry() {
                lastActiveDisplayID = preferred.displayID
                preferred.panel.makeKeyAndOrderFront(nil)
            }
            syncFocusGlobalMouseMonitor()
            applyActiveCursorNowAndNextTick()
        }
    }

    private func preferredCanvasEntry() -> (displayID: CGDirectDisplayID, panel: CanvasPanel, view: AnnotationCanvasView)? {
        if let screen = preferredEnabledScreen() {
            let id = DisplayInfo.displayID(for: screen)
            if let entry = canvasPanels[id] {
                return (id, entry.panel, entry.view)
            }
        }
        if let id = lastActiveDisplayID, let entry = canvasPanels[id] {
            return (id, entry.panel, entry.view)
        }
        if let first = canvasPanels.first {
            return (first.key, first.value.panel, first.value.view)
        }
        return nil
    }

    // MARK: - Show / Hide Lifecycle

    func toggleOverlay() {
        if state.isOverlayVisible {
            hideOverlay(suppressAutoClear: false)
        } else {
            showOverlay()
        }
    }

    func showOverlay() {
        guard state.isAppEnabled else { return }
        reconcileScreens(createMissingPanels: true)
        guard !canvasPanels.isEmpty else { return }

        state.isOverlayVisible = true
        DiagnosticLogger.shared.log(
            "overlay",
            "show",
            details: "panels=\(self.canvasPanels.count) tool=\(self.state.activeTool.rawValue)"
        )

        presentActiveCanvasPanels()
        syncToolbarVisibility()
    }

    func hideOverlay(suppressAutoClear: Bool = false) {
        guard state.isOverlayVisible else { return }
        DiagnosticLogger.shared.log(
            "overlay",
            "hide",
            details: "suppressAutoClear=\(suppressAutoClear) autoClear=\(self.state.autoClearOnHide) tool=\(self.state.activeTool.rawValue)"
        )
        state.isOverlayVisible = false
        cancelPendingCursorWorkItems()
        stopFocusGlobalMouseMonitor()
        let shouldClear = !suppressAutoClear && state.autoClearOnHide

        for entry in canvasPanels.values {
            entry.view.prepareForHide(autoClear: shouldClear)
            entry.panel.orderOut(nil)
        }
        retireEmptyPanels()
        syncCameraWindowLevels()
    }

    private func retireToolbarPanel() {
        guard let panel = toolbarPanel else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        toolbarPanel = nil
    }

    /// Releases backing stores for hidden canvas panels that retain NO content on either surface,
    /// all hidden backdrop panels, and any hidden floating toolbar panel (all recreated lazily on demand).
    /// H1: gated on `hasAnyRetainedContent` (screen AND board surfaces, incl. undo/redo history) — `hasStrokes`
    /// only inspects the ACTIVE surface, so hiding from Whiteboard mode used to destroy screen annotations.
    func retireEmptyPanels() {
        guard !state.isOverlayVisible else { return }
        let emptyIDs = canvasPanels.compactMap { id, entry -> CGDirectDisplayID? in
            entry.view.hasAnyRetainedContent ? nil : id
        }
        for id in emptyIDs {
            observedBoardContentGenerations.removeValue(forKey: id)
            if let entry = canvasPanels.removeValue(forKey: id) {
                entry.panel.orderOut(nil)
                entry.panel.contentView = nil
                entry.panel.close()
            }
        }
        for backdrop in boardBackdropPanels.values {
            backdrop.orderOut(nil)
            backdrop.contentView = nil
            backdrop.close()
        }
        boardBackdropPanels.removeAll()
        retireToolbarPanel()
        refreshHistoryState(scheduleAutoSave: false)
    }

    // MARK: - Per-Display Reconciliation (Excluded Screens Have No Overlay)

    private func handleDisplaySelectionChanged() {
        cachedHUDTargetScreen = nil
        reconcileScreens(createMissingPanels: state.isOverlayVisible)
        if state.isOverlayVisible {
            presentActiveCanvasPanels()
            syncToolbarVisibility()
        }
        syncKeystrokeHUDPanel()
        if state.showCameraOverlay {
            updateCameraPanelPlacement(for: nil, animated: false)
        }
    }

    private func presentActiveCanvasPanels() {
        let preferredScreen = preferredEnabledScreen()
        let preferredDisplayID = preferredScreen.map(DisplayInfo.displayID(for:))
        let cursorLocation = NSEvent.mouseLocation

        for (displayID, entry) in canvasPanels {
            entry.panel.ignoresMouseEvents = isMenuTracking
            entry.panel.updateLevel(for: state.boardMode)
            entry.view.syncBoardMode()
            entry.view.syncVisualConfig()

            if !isMenuTracking, displayID == preferredDisplayID {
                entry.panel.makeKeyAndOrderFront(nil)
            } else {
                entry.panel.orderFrontRegardless()
            }
            if isMenuTracking {
                entry.view.setMenuTrackingPaused(true)
            }

            // Sync tool/focus/cursor AFTER the panel is ordered front so WindowServer registers
            // cursor rects on the mapped window immediately.
            entry.view.syncToolAndFocusState(cursorScreenPoint: cursorLocation)
        }

        if let preferredDisplayID, canvasPanels[preferredDisplayID] != nil {
            lastActiveDisplayID = preferredDisplayID
        }

        syncFocusGlobalMouseMonitor()
        applyActiveCursorNowAndNextTick()
        syncCameraWindowLevels()
    }

    /// Returns `true` when `screenPoint` is over floating chrome (active menu, visible ToolbarPanel,
    /// interactive camera overlay / tucked PiP tab, or the macOS Menu Bar in transparent mode) so the
    /// canvas yields the cursor to that chrome instead of overriding it with the tool cursor.
    func isPointerOverNonCanvasChrome(at screenPoint: NSPoint) -> Bool {
        if isMenuTracking {
            return true
        }
        if let toolbarPanel, toolbarPanel.isVisible, NSMouseInRect(screenPoint, toolbarPanel.frame, false) {
            return true
        }
        for panel in cameraOverlayPanels.values where panel.isVisible && !panel.ignoresMouseEvents {
            if panel.isTucked {
                let winPt = panel.convertPoint(fromScreen: screenPoint)
                let localPt = panel.overlayContentView.convert(winPt, from: nil)
                if panel.overlayContentView.tuckHandleFrameInContent.contains(localPt) {
                    return true
                }
            } else if NSMouseInRect(screenPoint, panel.frame, false) {
                return true
            }
        }
        if state.boardMode == .transparent,
           let screen = NSScreen.screens.first(where: { NSMouseInRect(screenPoint, $0.frame, false) }),
           screen.frame.maxY > screen.visibleFrame.maxY,
           screenPoint.y >= screen.visibleFrame.maxY {
            return true
        }
        return false
    }

    /// Global `.mouseMoved` monitor active while the overlay is visible & interactive (0% idle CPU when hidden).
    /// Needed because `CanvasPanel` is a `.nonactivatingPanel` (DemoRig isn't the active app), so macOS
    /// delivers hover `mouseMoved` events globally — driving both Focus spotlight tracking and reliable colored
    /// cursor restoration after leaving the Menu Bar, Toolbar, Camera PiP tab, or another app.
    private func syncFocusGlobalMouseMonitor() {
        let shouldMonitor = state.isOverlayVisible && !isMenuTracking
        if shouldMonitor {
            guard focusGlobalMouseMonitor == nil else { return }
            focusGlobalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                let ts = event.timestamp
                let loc = NSEvent.mouseLocation
                // M11: carry the real stylus flag (Apple Pencil / Sidecar hover) through coalescing.
                let isStylus = AnnotationCanvasView.isStylusEvent(event)
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleGlobalOverlayMouseMoved(at: loc, timestamp: ts, isStylus: isStylus)
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.handleGlobalOverlayMouseMoved(at: loc, timestamp: ts, isStylus: isStylus)
                    }
                }
            }
        } else {
            stopFocusGlobalMouseMonitor()
        }
    }

    private func handleGlobalOverlayMouseMoved(at screenPoint: NSPoint, timestamp: TimeInterval, isStylus: Bool) {
        guard state.isOverlayVisible, !isMenuTracking else { return }
        if state.activeTool == .focus && state.boardMode == .transparent {
            coalesceGlobalFocusMouseMoved(at: screenPoint, timestamp: timestamp, isStylus: isStylus)
        }
        let overChrome = isPointerOverNonCanvasChrome(at: screenPoint)
        let justExitedChrome = wasPointerOverNonCanvasChrome && !overChrome
        wasPointerOverNonCanvasChrome = overChrome
        if !overChrome, !canvasPanels.values.contains(where: { $0.view.isDrawingActive }) {
            let now = CACurrentMediaTime()
            if justExitedChrome || (now - lastGlobalCursorRefreshTime) >= 0.08 {
                lastGlobalCursorRefreshTime = now
                applyActiveCursorOnce(at: screenPoint)
            }
        }
    }

    private func stopFocusGlobalMouseMonitor() {
        if let focusGlobalMouseMonitor {
            NSEvent.removeMonitor(focusGlobalMouseMonitor)
            self.focusGlobalMouseMonitor = nil
        }
        pendingGlobalFocusFlush?.cancel()
        pendingGlobalFocusFlush = nil
        pendingGlobalFocusPoint = nil
        wasPointerOverNonCanvasChrome = false
    }

    private func coalesceGlobalFocusMouseMoved(at screenPoint: NSPoint, timestamp: TimeInterval, isStylus: Bool) {
        let now = CACurrentMediaTime()
        let elapsed = now - lastGlobalFocusDispatchTime
        if elapsed >= Self.focusCoalesceInterval {
            pendingGlobalFocusFlush?.cancel()
            pendingGlobalFocusFlush = nil
            pendingGlobalFocusPoint = nil
            lastGlobalFocusDispatchTime = now
            handleGlobalFocusMouseMoved(at: screenPoint, timestamp: timestamp, isStylus: isStylus)
            return
        }

        pendingGlobalFocusPoint = (screenPoint, timestamp, isStylus)
        guard pendingGlobalFocusFlush == nil else { return }
        let delay = Self.focusCoalesceInterval - elapsed
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingGlobalFocusFlush = nil
            guard let pending = self.pendingGlobalFocusPoint else { return }
            self.pendingGlobalFocusPoint = nil
            self.lastGlobalFocusDispatchTime = CACurrentMediaTime()
            self.handleGlobalFocusMouseMoved(at: pending.point, timestamp: pending.timestamp, isStylus: pending.isStylus)
        }
        pendingGlobalFocusFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleGlobalFocusMouseMoved(at screenPoint: NSPoint, timestamp: TimeInterval, isStylus: Bool) {
        guard state.isOverlayVisible, state.activeTool == .focus else { return }
        for entry in canvasPanels.values {
            entry.view.handleGlobalFocusMouseMoved(screenPoint: screenPoint, timestamp: timestamp, isStylus: isStylus)
        }
    }

    private func cancelPendingCursorWorkItems() {
        for item in pendingCursorWorkItems {
            item.cancel()
        }
        pendingCursorWorkItems.removeAll()
    }

    private func applyActiveCursorOnce(at cursorLocation: NSPoint = NSEvent.mouseLocation) {
        guard state.isOverlayVisible, !isMenuTracking else { return }
        for entry in canvasPanels.values {
            entry.view.applyCursorIfPointerInside(cursorScreenPoint: cursorLocation, force: true)
        }
    }

    /// Applies the active tool cursor immediately after panels are ordered front, and again after
    /// WindowServer finishes mapping the `.nonactivatingPanel` or dismissing a menu bar popup.
    private func applyActiveCursorNowAndNextTick() {
        cancelPendingCursorWorkItems()
        guard state.isOverlayVisible, !isMenuTracking else { return }

        applyActiveCursorOnce()

        let nextTick = DispatchWorkItem { [weak self] in
            self?.applyActiveCursorOnce()
        }
        let delayed60 = DispatchWorkItem { [weak self] in
            self?.applyActiveCursorOnce()
        }
        let delayed160 = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.applyActiveCursorOnce()
            self.pendingCursorWorkItems.removeAll()
        }
        pendingCursorWorkItems = [nextTick, delayed60, delayed160]
        DispatchQueue.main.async(execute: nextTick)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: delayed60)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: delayed160)
    }

    private func reconcileScreens(createMissingPanels: Bool) {
        state.refreshConnectedDisplays()
        let enabled = enabledScreens()
        var activeIDs = Set<CGDirectDisplayID>()

        for screen in enabled {
            let id = DisplayInfo.displayID(for: screen)
            activeIDs.insert(id)

            if let existing = canvasPanels[id] {
                if existing.panel.frame != screen.frame {
                    existing.panel.setFrame(screen.frame, display: state.isOverlayVisible)
                }
                if let backdrop = boardBackdropPanels[id], backdrop.frame != screen.frame {
                    backdrop.setFrame(screen.frame, display: state.isOverlayVisible && state.boardMode != .transparent)
                }
            } else if createMissingPanels {
                installCanvasPanel(
                    displayID: id,
                    screenFrame: screen.frame,
                    displayPersistentID: DisplayInfo.persistentIdentifier(for: id)
                )
            }
        }

        retireCanvasPanels(canvasPanels.keys.filter { !activeIDs.contains($0) })
        refreshHistoryState(scheduleAutoSave: false)
    }

    @discardableResult
    private func installCanvasPanel(
        displayID id: CGDirectDisplayID,
        screenFrame: NSRect,
        displayPersistentID: String
    ) -> AnnotationCanvasView {
        let panel = CanvasPanel(screenFrame: screenFrame)
        let canvasView = AnnotationCanvasView(
            frame: NSRect(origin: .zero, size: screenFrame.size),
            state: state,
            displayPersistentID: displayPersistentID
        )
        canvasView.usesExternalBoardBackdrop = true
        canvasView.onBoardBackdropChanged = { [weak self] panOffset in
            self?.syncBoardBackdropPanel(for: id, panOffset: panOffset)
        }
        canvasView.autoresizingMask = [.width, .height]
        canvasView.onHistoryStateChanged = { [weak self] in
            guard let self else { return }
            self.lastActiveDisplayID = id
            // H5: board dirtiness is derived from `boardContentGeneration` inside `refreshHistoryState`,
            // never from the (possibly already switched) `state.boardMode`.
            self.refreshHistoryState(scheduleAutoSave: true)
        }
        canvasView.onPassiveStateChanged = { [weak self] in
            self?.refreshHistoryState(scheduleAutoSave: false)
        }
        canvasView.shouldYieldCursorToFloatingChrome = { [weak self] screenPoint in
            self?.isPointerOverNonCanvasChrome(at: screenPoint) ?? false
        }
        panel.contentView = canvasView
        panel.onKeyDown = { [weak self] event in
            self?.handleCanvasKeyEvent(event, on: id) ?? false
        }
        panel.onDidBecomeKey = { [weak self] in
            self?.applyActiveCursorOnce()
        }
        canvasPanels[id] = (panel, canvasView)
        observedBoardContentGenerations[id] = (ObjectIdentifier(canvasView), canvasView.boardContentGeneration)
        return canvasView
    }

    /// Retires canvas panels for disconnected / user-excluded displays. H4: when any of them holds board
    /// content, the COMPLETE multi-display board is flushed into the current `.wb` session first and the
    /// session is rotated, so later auto-saves of the remaining displays can never overwrite the rescued file.
    private func retireCanvasPanels(_ retiredIDs: [CGDirectDisplayID]) {
        guard !retiredIDs.isEmpty else { return }
        let retiresBoardContent = retiredIDs.contains { canvasPanels[$0]?.view.hasBoardStrokes == true }
        if retiresBoardContent {
            syncBoardMutationGeneration()
            flushWhiteboardAutoSave(rotateSession: true)
        }

        // Safely retire panels for disconnected OR user-excluded displays (business as usual on excluded screens).
        for id in retiredIDs {
            guard let entry = canvasPanels.removeValue(forKey: id) else { continue }
            observedBoardContentGenerations.removeValue(forKey: id)
            entry.view.prepareForHide(autoClear: true)
            entry.panel.orderOut(nil)
            entry.panel.contentView = nil
            entry.panel.close()
            if let backdrop = boardBackdropPanels.removeValue(forKey: id) {
                backdrop.orderOut(nil)
                backdrop.contentView = nil
                backdrop.close()
            }
        }
        if retiresBoardContent {
            // Remaining displays' board content starts a fresh session file and must be saved again.
            boardMutationGeneration &+= 1
        }
    }

    // MARK: - Test Seams

    /// Installs a hidden canvas panel for `displayID` without ordering it on screen (tests only).
    @discardableResult
    func installCanvasPanelForTesting(displayID: CGDirectDisplayID, frame: NSRect) -> AnnotationCanvasView {
        installCanvasPanel(displayID: displayID, screenFrame: frame, displayPersistentID: "test-display-\(displayID)")
    }

    /// Canvas views of every live panel keyed by display ID (tests / diagnostics).
    var canvasViewsByDisplayID: [CGDirectDisplayID: AnnotationCanvasView] {
        canvasPanels.mapValues(\.view)
    }

    /// Returns `true` when a new `ToolbarPanel` was created.
    @discardableResult
    private func ensureToolbarPanel() -> Bool {
        guard toolbarPanel == nil else { return false }
        let panel = ToolbarPanel(state: state)
        panel.onPointerExited = { [weak self] in
            self?.applyActiveCursorNowAndNextTick()
        }
        toolbarPanel = panel
        applyChromeCaptureExclusion()
        return true
    }

    /// `true` when the floating toolbar must be invisible to screen capture (H2): a recording is active
    /// AND "Hide Floating Toolbar in Recording" is on.
    var shouldExcludeToolbarFromCapture: Bool {
        excludeChromeFromCapture && state.recordingHideToolbar
    }

    /// [v2 contract] Applies `sharingType` to chrome panels based on `excludeChromeFromCapture`.
    /// `.none` keeps a toolbar created mid-recording out of the stream even before the recording's
    /// `SCContentFilter` is refreshed via `onChromeWindowsChanged`.
    func applyChromeCaptureExclusion() {
        let sharing: NSWindow.SharingType = shouldExcludeToolbarFromCapture ? .none : .readOnly
        if let toolbarPanel, toolbarPanel.sharingType != sharing {
            toolbarPanel.sharingType = sharing
        }
    }

    /// Re-applies toolbar capture exclusion (and refreshes an active recording's filter) whenever the
    /// "Hide Floating Toolbar in Recording" preference flips mid-recording.
    private func observeRecordingHideToolbar() {
        withObservationTracking {
            _ = state.recordingHideToolbar
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyChromeCaptureExclusion()
                if self.excludeChromeFromCapture {
                    self.onChromeWindowsChanged?()
                }
                self.observeRecordingHideToolbar()
            }
        }
    }

    /// Current `sharingType` of the floating toolbar (nil when no toolbar exists). Tests / diagnostics.
    var toolbarSharingType: NSWindow.SharingType? {
        toolbarPanel?.sharingType
    }

    /// [v2 contract] Re-syncs features gated on macOS privacy permissions (camera overlays, keystrokes HUD)
    /// after the user grants access, so pre-created panels never stay black/inert.
    func resyncPermissionDependentFeatures() {
        syncKeystrokes(promptIfNeeded: false)
        syncCameraOverlay(promptIfNeeded: false)
    }

    /// Returns DemoRig chrome window IDs to exclude from `SCContentFilter` recordings
    /// (floating toolbar when `recordingHideToolbar` is on, plus titled utility windows like Settings/Updater),
    /// while keeping annotations (`CanvasPanel`), boards (`BoardBackdropPanel`), `KeystrokeHUDPanel`, and `CameraOverlayPanel` visible.
    func recordingExcludedWindowNumbers() -> Set<CGWindowID> {
        var excluded = Set<CGWindowID>()
        if state.recordingHideToolbar, let num = toolbarPanel?.windowNumber, num > 0 {
            excluded.insert(CGWindowID(num))
        }
        for window in NSApplication.shared.windows {
            if window is CanvasPanel || window is BoardBackdropPanel || window is KeystrokeHUDPanel || window is CameraOverlayPanel || window is ToolbarPanel {
                continue
            }
            if (window is RecordingStatusHUDPanel || window is KeyboardCleaningHUDPanel || window.styleMask.contains(.titled)), window.windowNumber > 0 {
                excluded.insert(CGWindowID(window.windowNumber))
            }
        }
        return excluded
    }

    // MARK: - Keystrokes HUD Lifecycle (Independent of Drawing Overlay)

    private func syncKeystrokes(promptIfNeeded: Bool) {
        keystrokeStore.applyLimit(maxCount: state.keystrokeMaxCount)
        keystrokeMonitor.ignoredBundleIdentifiers = state.ignoredKeystrokeBundleIDs
        keystrokeMonitor.ignoredBundlePaths = Set(state.keystrokeIgnoredApps.compactMap(\.bundlePath))
        keystrokeMonitor.shouldIgnoreEvent = { [weak self] event in
            guard let self else { return false }
            return KeystrokeMonitor.shouldIgnoreShortcut(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                isOverlayVisible: self.state.isOverlayVisible,
                shortcuts: self.state.shortcuts,
                ignoredShortcuts: self.state.ignoredKeystrokeShortcuts
            )
        }

        if state.isAppEnabled && state.showKeystrokes {
            if !keystrokeMonitor.isRunning {
                keystrokeMonitor.start(promptIfNeeded: promptIfNeeded) { [weak self] label in
                    guard let self, self.state.isAppEnabled, self.state.showKeystrokes else { return }
                    self.keystrokeStore.record(
                        label: label,
                        maxCount: self.state.keystrokeMaxCount,
                        duration: self.state.keystrokeDuration
                    )
                }
            } else {
                keystrokeMonitor.refreshPermissionStatus()
            }
            syncKeystrokeHUDPanel()
        } else {
            hudOrderOutTask?.cancel()
            hudOrderOutTask = nil
            keystrokeMonitor.stop()
            keystrokeStore.clear()
            closeKeystrokeHUDPanel()
        }
    }

    private func closeKeystrokeHUDPanel() {
        cachedHUDTargetScreen = nil
        guard let panel = keystrokeHUDPanel else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        keystrokeHUDPanel = nil
    }

    private func resolvedHUDTargetScreen() -> NSScreen? {
        if let cached = cachedHUDTargetScreen {
            return cached
        }
        let resolved = preferredEnabledScreen() ?? screenContainingCursor() ?? NSScreen.main ?? NSScreen.screens.first
        cachedHUDTargetScreen = resolved
        return resolved
    }

    private func syncKeystrokeHUDPanel() {
        guard state.isAppEnabled && state.showKeystrokes else {
            hudOrderOutTask?.cancel()
            hudOrderOutTask = nil
            closeKeystrokeHUDPanel()
            return
        }

        if keystrokeStore.entries.isEmpty {
            hudOrderOutTask?.cancel()
            hudOrderOutTask = nil
            guard let panel = keystrokeHUDPanel, panel.isVisible else { return }
            // Delay orderOut slightly so the final keystroke pill completes its graceful fade/slide exit animation.
            hudOrderOutTask = Task { [weak self, weak panel] in
                try? await Task.sleep(for: .milliseconds(420))
                guard !Task.isCancelled, let self, self.keystrokeStore.entries.isEmpty else { return }
                self.cachedHUDTargetScreen = nil
                panel?.orderOut(nil)
            }
            return
        }

        hudOrderOutTask?.cancel()
        hudOrderOutTask = nil

        if keystrokeHUDPanel == nil {
            keystrokeHUDPanel = KeystrokeHUDPanel(state: state, store: keystrokeStore)
        }

        guard let panel = keystrokeHUDPanel,
              let screen = resolvedHUDTargetScreen() else {
            keystrokeHUDPanel?.orderOut(nil)
            return
        }

        panel.updatePlacement(screen: screen, position: state.keystrokePosition)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    // MARK: - Camera Overlay Lifecycle (Multi-Camera, Independent & Above Canvas)

    /// Resolves only cameras that are explicitly selected, currently enabled, and physically connected.
    /// Never auto-connects unselected cameras or falls back to a system default device.
    nonisolated static func resolveActiveCameraIDs(
        selectedCameraIDs: [String],
        enabledCameraIDs: [String],
        connectedDeviceIDs: Set<String>
    ) -> [String] {
        let selectedSet = Set(selectedCameraIDs)
        var seen = Set<String>()
        var active: [String] = []
        for id in enabledCameraIDs where selectedSet.contains(id) && connectedDeviceIDs.contains(id) {
            if seen.insert(id).inserted {
                active.append(id)
            }
        }
        return active
    }

    private func resolvedActiveCameraIDs() -> [String] {
        Self.resolveActiveCameraIDs(
            selectedCameraIDs: state.selectedCameraIDs,
            enabledCameraIDs: state.enabledCameraIDs,
            connectedDeviceIDs: Set(cameraCaptureManager.availableDevices.map(\.id))
        )
    }

    private func syncCameraOverlay(promptIfNeeded: Bool) {
        if isSyncingCameraOverlay {
            needsCameraOverlayResync = true
            // Preserve promptIfNeeded conservatively: never escalate `false` to `true` during a
            // non-prompting sync (e.g. auto-enabling the default camera inside `init`).
            if promptIfNeeded && !isSyncingCameraWithoutPrompt {
                pendingCameraResyncPrompt = true
            }
            return
        }

        isSyncingCameraOverlay = true
        var nextPrompt = promptIfNeeded
        defer {
            isSyncingCameraOverlay = false
            isSyncingCameraWithoutPrompt = false
            needsCameraOverlayResync = false
            pendingCameraResyncPrompt = false
        }

        while true {
            needsCameraOverlayResync = false
            pendingCameraResyncPrompt = false
            isSyncingCameraWithoutPrompt = !nextPrompt
            performCameraOverlaySync(promptIfNeeded: nextPrompt)
            guard needsCameraOverlayResync else { break }
            nextPrompt = pendingCameraResyncPrompt
        }
    }

    private func performCameraOverlaySync(promptIfNeeded: Bool) {
        guard state.isAppEnabled && state.showCameraOverlay else {
            stopCameraHoverMonitors()
            for panel in cameraOverlayPanels.values {
                panel.detachSession()
                panel.resetHoverState()
                panel.orderOut(nil)
                panel.close()
            }
            cameraOverlayPanels.removeAll()
            lastAppliedCameraProfiles.removeAll()
            cameraCaptureManager.stopAll()
            return
        }

        cameraCaptureManager.refreshDevices()
        state.rememberCameraNames(cameraCaptureManager.availableDevices)
        let activeIDs = resolvedActiveCameraIDs()
        let activeSet = Set(activeIDs)

        cameraCaptureManager.syncActiveCameras(
            desiredDeviceIDs: activeIDs,
            promptIfNeeded: promptIfNeeded,
            refreshDeviceList: false
        )

        // Retire panels for cameras no longer active
        for (id, panel) in cameraOverlayPanels where !activeSet.contains(id) {
            panel.detachSession()
            panel.resetHoverState()
            panel.orderOut(nil)
            panel.close()
            cameraOverlayPanels.removeValue(forKey: id)
            lastAppliedCameraProfiles.removeValue(forKey: id)
        }

        // Create or update one floating panel per active camera
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        var newlyCreatedTuckIDs: Set<String> = []
        for cameraID in activeIDs {
            let profile = state.profile(for: cameraID)
            let liveSession = cameraCaptureManager.session(for: cameraID)
            if let existing = cameraOverlayPanels[cameraID] {
                existing.updateSession(liveSession)
                existing.apply(profile: profile)
                if !existing.isVisible {
                    existing.orderFrontRegardless()
                }
            } else {
                let deviceName = cameraCaptureManager.availableDevices.first(where: { $0.id == cameraID })?.name ?? "Camera"
                let created = CameraOverlayPanel(
                    cameraID: cameraID,
                    cameraName: deviceName,
                    session: liveSession,
                    profile: profile
                )
                created.onPositionCommitted = { [weak self] origin, snapped in
                    self?.state.commitCameraDrag(for: cameraID, origin: origin, snappedPosition: snapped)
                    self?.applyCameraZOrder()
                }
                created.onContextMenuAction = { [weak self] action in
                    self?.handleCameraContextMenuAction(action, for: cameraID)
                }
                created.onToggleFullScreen = { [weak self] in
                    self?.toggleCameraFullScreen(for: cameraID, animated: true)
                }
                created.onShiftOptionClickTuck = { [weak self] in
                    self?.tuckCameraToNearestEdge(for: cameraID, animated: true)
                }
                created.onTuckStateChanged = { [weak self] _ in
                    self?.syncCameraWindowLevels()
                    self?.evaluateCameraHoverState()
                }
                created.onNeedsZOrderSync = { [weak self] in
                    self?.applyCameraZOrder()
                }
                created.overlayContentView.onTuckHandleHoverExited = { [weak self] in
                    guard let self, self.state.isOverlayVisible else { return }
                    self.applyActiveCursorNowAndNextTick()
                }
                cameraOverlayPanels[cameraID] = created
                created.orderFrontRegardless()
                if profile.startTucked {
                    newlyCreatedTuckIDs.insert(cameraID)
                }
            }

            lastAppliedCameraProfiles[cameraID] = profile
        }

        updateCameraPanelPlacement(for: nil, animated: false)
        for cameraID in newlyCreatedTuckIDs {
            guard let panel = cameraOverlayPanels[cameraID] else { continue }
            let profile = state.profile(for: cameraID)
            let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            if let screen = cameraTargetScreen(containing: center, panelScreen: panel.screen) {
                let preferred = profile.preferredTuckEdge(in: screen.visibleFrame)
                // M7: never tuck onto a seam shared with another display (the off-screen part of the
                // panel would protrude onto the neighbour and swallow clicks there).
                if let edge = Self.safeTuckEdge(
                    preferred: preferred,
                    allowOpposite: true,
                    panelFrame: panel.frame,
                    screenFrame: screen.frame,
                    allScreenFrames: NSScreen.screens.map(\.frame)
                ) {
                    panel.tuck(to: edge, in: screen.visibleFrame, animated: false)
                }
            }
        }
        _ = applyEffectiveCameraWindowLevels(optionKeyHeld: optionHeld)
        syncCameraHoverMonitors()
        evaluateCameraHoverState()
        applyCameraZOrder()
    }

    /// Lightweight camera profile update path that avoids `AVCaptureDevice.DiscoverySession`
    /// and skips snapping window frames on position-only edits so animated moves remain smooth.
    private func applyCameraProfilesWithoutDiscovery() {
        guard state.showCameraOverlay, !cameraOverlayPanels.isEmpty else { return }

        let optionHeld = NSEvent.modifierFlags.contains(.option)
        var needsHoverSync = false
        var needsLevelOrZOrderSync = false

        for (cameraID, panel) in cameraOverlayPanels {
            let profile = state.profile(for: cameraID)
            let previous = lastAppliedCameraProfiles[cameraID]
            guard previous != profile else { continue }
            lastAppliedCameraProfiles[cameraID] = profile

            let nonPositionChanged: Bool
            if let previous {
                var normalizedPrev = previous
                normalizedPrev.position = profile.position
                normalizedPrev.customOrigin = profile.customOrigin
                nonPositionChanged = (normalizedPrev != profile)
            } else {
                nonPositionChanged = true
            }

            guard nonPositionChanged else {
                // Position-only updates are either committed from an in-place drag or immediately
                // followed by an animated `onCameraPositionChanged`.
                continue
            }

            panel.apply(profile: profile)
            if !profile.optionDoubleClickFullScreen && panel.isFullScreen {
                let fallbackScreen = panel.screen ?? preferredEnabledScreen() ?? NSScreen.main ?? NSScreen.screens.first
                panel.exitFullScreen(
                    fallbackVisibleFrame: fallbackScreen?.visibleFrame,
                    expectedSize: profile.overlaySize,
                    animated: true
                )
                needsHoverSync = true
                needsLevelOrZOrderSync = true
            }

            if previous?.layerIndex != profile.layerIndex || previous?.hoverBehavior != profile.hoverBehavior {
                needsLevelOrZOrderSync = true
            }

            let sizeChanged = (previous?.overlaySize != profile.overlaySize)
            let positionAlsoChanged = (previous?.position != profile.position || previous?.customOrigin != profile.customOrigin)
            if sizeChanged || positionAlsoChanged {
                updateCameraPanelPlacement(for: cameraID, animated: false)
            }

            if previous?.hoverBehavior != profile.hoverBehavior || previous?.hoverOpacity != profile.hoverOpacity {
                needsHoverSync = true
            }
        }

        if needsLevelOrZOrderSync {
            _ = applyEffectiveCameraWindowLevels(optionKeyHeld: optionHeld)
        }
        if needsHoverSync {
            syncCameraHoverMonitors()
            evaluateCameraHoverState()
        }
        if needsLevelOrZOrderSync {
            applyCameraZOrder()
        }
    }

    private func updateCameraPanelPlacement(for targetCameraID: String?, animated: Bool) {
        guard state.showCameraOverlay else { return }

        let panelsToUpdate: [(String, CameraOverlayPanel)]
        if let targetCameraID, let panel = cameraOverlayPanels[targetCameraID] {
            panelsToUpdate = [(targetCameraID, panel)]
        } else {
            panelsToUpdate = Array(cameraOverlayPanels)
        }

        for (cameraID, panel) in panelsToUpdate {
            let profile = state.profile(for: cameraID)
            let size = profile.overlaySize

            let targetScreen: NSScreen?
            if let customOrigin = profile.customOrigin {
                let customCenter = NSPoint(x: customOrigin.x + size.width * 0.5, y: customOrigin.y + size.height * 0.5)
                // M7: resolve only across user-enabled displays so a camera is never stranded on an excluded one.
                targetScreen = cameraTargetScreen(containing: customCenter, panelScreen: nil)
            } else {
                targetScreen = preferredEnabledScreen()
                    ?? screenContainingCursor()
                    ?? NSScreen.main
                    ?? NSScreen.screens.first
            }

            guard let screen = targetScreen else { continue }

            if panel.isFullScreen {
                panel.updateFrame(screen.frame, animated: animated)
                continue
            }

            if let tuckedEdge = panel.tuckedEdge {
                let tuckedTarget = tuckedEdge.tuckedFrame(
                    for: size,
                    currentY: panel.frame.origin.y,
                    in: screen.visibleFrame
                )
                panel.updateFrame(tuckedTarget, animated: animated)
                continue
            }

            let targetFrame: NSRect
            if let customOrigin = profile.customOrigin {
                let visible = screen.visibleFrame
                let minX = visible.minX + 8
                let maxX = max(minX, visible.maxX - size.width - 8)
                let minY = visible.minY + 8
                let maxY = max(minY, visible.maxY - size.height - 8)
                targetFrame = NSRect(
                    x: round(min(max(customOrigin.x, minX), maxX)),
                    y: round(min(max(customOrigin.y, minY), maxY)),
                    width: round(size.width),
                    height: round(size.height)
                )
            } else {
                targetFrame = profile.position.frame(for: size, in: screen.visibleFrame)
            }

            panel.updateFrame(targetFrame, animated: animated)
        }
    }

    private func syncCameraHoverMonitors() {
        let hasVisibleCameras = state.showCameraOverlay && !cameraOverlayPanels.isEmpty
        let anyHoverActive = hasVisibleCameras && cameraOverlayPanels.keys.contains {
            state.profile(for: $0).hoverBehavior != .off
        }

        if anyHoverActive {
            if cameraHoverMouseMonitor == nil {
                cameraHoverMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            self?.coalesceCameraHoverEvaluation()
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            self?.coalesceCameraHoverEvaluation()
                        }
                    }
                }
            }
            if cameraHoverLocalMouseMonitor == nil {
                cameraHoverLocalMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                    self?.coalesceCameraHoverEvaluation()
                    return event
                }
            }
        } else {
            if let cameraHoverMouseMonitor {
                NSEvent.removeMonitor(cameraHoverMouseMonitor)
                self.cameraHoverMouseMonitor = nil
            }
            if let cameraHoverLocalMouseMonitor {
                NSEvent.removeMonitor(cameraHoverLocalMouseMonitor)
                self.cameraHoverLocalMouseMonitor = nil
            }
            isCameraHoverFlushPending = false
        }

        if hasVisibleCameras {
            lastOptionKeyHeld = NSEvent.modifierFlags.contains(.option)
            if cameraHoverFlagsMonitor == nil {
                cameraHoverFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    let flags = event.modifierFlags
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            self?.handleCameraFlagsChanged(flags)
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            self?.handleCameraFlagsChanged(flags)
                        }
                    }
                }
            }
            if cameraHoverLocalFlagsMonitor == nil {
                cameraHoverLocalFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    self?.handleCameraFlagsChanged(event.modifierFlags)
                    return event
                }
            }
        } else {
            stopCameraHoverMonitors()
            for panel in cameraOverlayPanels.values {
                panel.resetHoverState(optionKeyHeld: false)
            }
        }
    }

    private func handleCameraFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        let optionHeld = flags.contains(.option)
        guard optionHeld != lastOptionKeyHeld else { return }
        evaluateCameraHoverState(optionHeld: optionHeld)
    }

    private func stopCameraHoverMonitors() {
        if let cameraHoverMouseMonitor {
            NSEvent.removeMonitor(cameraHoverMouseMonitor)
            self.cameraHoverMouseMonitor = nil
        }
        if let cameraHoverLocalMouseMonitor {
            NSEvent.removeMonitor(cameraHoverLocalMouseMonitor)
            self.cameraHoverLocalMouseMonitor = nil
        }
        if let cameraHoverFlagsMonitor {
            NSEvent.removeMonitor(cameraHoverFlagsMonitor)
            self.cameraHoverFlagsMonitor = nil
        }
        if let cameraHoverLocalFlagsMonitor {
            NSEvent.removeMonitor(cameraHoverLocalFlagsMonitor)
            self.cameraHoverLocalFlagsMonitor = nil
        }
        isCameraHoverFlushPending = false
        cameraHoverTimer?.cancel()
        cameraHoverTimer = nil
        lastOptionKeyHeld = false
    }

    private func ensureCameraHoverTimer() -> DispatchSourceTimer {
        if let existing = cameraHoverTimer {
            return existing
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isCameraHoverFlushPending else { return }
                self.isCameraHoverFlushPending = false
                self.lastCameraHoverEvalTime = CACurrentMediaTime()
                self.evaluateCameraHoverState()
            }
        }
        timer.resume()
        cameraHoverTimer = timer
        return timer
    }

    private func coalesceCameraHoverEvaluation() {
        let now = CACurrentMediaTime()
        let elapsed = now - lastCameraHoverEvalTime
        if elapsed >= Self.cameraHoverCoalesceInterval {
            isCameraHoverFlushPending = false
            lastCameraHoverEvalTime = now
            evaluateCameraHoverState()
            return
        }

        guard !isCameraHoverFlushPending else { return }
        isCameraHoverFlushPending = true
        let delay = Self.cameraHoverCoalesceInterval - elapsed
        let timer = ensureCameraHoverTimer()
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(2))
    }

    private func evaluateCameraHoverState(optionHeld: Bool = NSEvent.modifierFlags.contains(.option)) {
        guard state.showCameraOverlay else { return }
        let cursor = NSEvent.mouseLocation
        if optionHeld != lastOptionKeyHeld {
            let wasOptionHeld = lastOptionKeyHeld
            lastOptionKeyHeld = optionHeld
            if applyEffectiveCameraWindowLevels(optionKeyHeld: optionHeld) {
                applyCameraZOrder()
            }
            if wasOptionHeld && !optionHeld && state.isOverlayVisible {
                applyActiveCursorNowAndNextTick()
            }
        }

        for (cameraID, panel) in cameraOverlayPanels {
            let profile = lastAppliedCameraProfiles[cameraID] ?? state.profile(for: cameraID)
            guard profile.hoverBehavior != .off else {
                panel.resetHoverState(optionKeyHeld: optionHeld)
                continue
            }

            let proximityFrame = panel.frame.insetBy(dx: -14, dy: -14)
            let isHovered = NSMouseInRect(cursor, proximityFrame, false)

            panel.updateHoverState(
                hovered: isHovered,
                behavior: profile.hoverBehavior,
                hoverOpacity: profile.hoverOpacity,
                optionKeyHeld: optionHeld
            )
        }
    }

    private func syncBoardBackdropPanel(for displayID: CGDirectDisplayID, panOffset: CGPoint) {
        if state.isOverlayVisible && state.boardMode != .transparent {
            let backdrop: BoardBackdropPanel
            if let existing = boardBackdropPanels[displayID] {
                backdrop = existing
            } else if let entry = canvasPanels[displayID] {
                let created = BoardBackdropPanel(screenFrame: entry.panel.frame)
                boardBackdropPanels[displayID] = created
                backdrop = created
            } else {
                return
            }
            backdrop.sync(
                boardMode: state.boardMode,
                pattern: state.boardPattern,
                patternSize: CGFloat(state.boardPatternSize),
                isWarmPaper: state.boardWarmPaper,
                panOffset: panOffset
            )
            if !backdrop.isVisible {
                backdrop.orderFrontRegardless()
            }
        } else if let backdrop = boardBackdropPanels.removeValue(forKey: displayID) {
            backdrop.orderOut(nil)
            backdrop.contentView = nil
            backdrop.close()
        }
    }

    private func syncCameraWindowLevels(optionKeyHeld: Bool = NSEvent.modifierFlags.contains(.option)) {
        guard state.showCameraOverlay else { return }
        _ = applyEffectiveCameraWindowLevels(optionKeyHeld: optionKeyHeld)
        applyCameraZOrder()
    }

    /// Computes monotonic `NSWindow.Level` values across active cameras in front-to-back
    /// `layerIndex` order so a higher-index (back) camera can never sit at a higher window level
    /// than a lower-index (front) camera — even when their `hoverBehavior` settings differ.
    nonisolated static func effectiveCameraWindowLevels(
        cameraIDs: [String],
        layerIndexForID: (String) -> Int,
        selectionOrder: [String],
        desiredLevelForID: (String) -> NSWindow.Level
    ) -> [String: NSWindow.Level] {
        let frontToBack = backToFrontCameraOrder(
            cameraIDs: cameraIDs,
            layerIndexForID: layerIndexForID,
            selectionOrder: selectionOrder
        ).reversed()

        var result: [String: NSWindow.Level] = [:]
        result.reserveCapacity(cameraIDs.count)
        var ceilingRawValue = Int.max

        for cameraID in frontToBack {
            let desired = desiredLevelForID(cameraID)
            let clampedRaw = min(desired.rawValue, ceilingRawValue)
            result[cameraID] = NSWindow.Level(rawValue: clampedRaw)
            ceilingRawValue = clampedRaw
        }
        return result
    }

    @discardableResult
    private func applyEffectiveCameraWindowLevels(optionKeyHeld: Bool) -> Bool {
        guard state.showCameraOverlay, !cameraOverlayPanels.isEmpty else { return false }
        let cameraIDs = Array(cameraOverlayPanels.keys)
        let effectiveLevels = Self.effectiveCameraWindowLevels(
            cameraIDs: cameraIDs,
            layerIndexForID: { [state] id in state.profile(for: id).layerIndex },
            selectionOrder: state.selectedCameraIDs,
            desiredLevelForID: { [state, cameraOverlayPanels] id in
                let profile = state.profile(for: id)
                let isTucked = cameraOverlayPanels[id]?.isTucked ?? false
                let isFullScreen = cameraOverlayPanels[id]?.isFullScreen ?? false
                return CameraOverlayPanel.targetWindowLevel(
                    hoverBehavior: profile.hoverBehavior,
                    isOverlayVisible: state.isOverlayVisible,
                    boardMode: state.boardMode,
                    optionKeyHeld: optionKeyHeld,
                    isTucked: isTucked,
                    isFullScreen: isFullScreen
                )
            }
        )

        var anyLevelChanged = false
        for (cameraID, panel) in cameraOverlayPanels {
            guard let target = effectiveLevels[cameraID] else { continue }
            if panel.applyWindowLevel(target) {
                anyLevelChanged = true
            }
        }
        return anyLevelChanged
    }

    /// Orders camera IDs back-to-front so applying `.above` in sequence places the camera
    /// with the lowest `layerIndex` strictly on top of all others.
    /// Ties break deterministically by `selectionOrder` (earlier selected stays on top),
    /// then lexicographically by camera ID.
    nonisolated static func backToFrontCameraOrder(
        cameraIDs: [String],
        layerIndexForID: (String) -> Int,
        selectionOrder: [String]
    ) -> [String] {
        guard cameraIDs.count > 1 else { return cameraIDs }
        var selectionRank: [String: Int] = [:]
        selectionRank.reserveCapacity(selectionOrder.count)
        for (idx, id) in selectionOrder.enumerated() where selectionRank[id] == nil {
            selectionRank[id] = idx
        }
        let fallbackRank = selectionOrder.count
        return cameraIDs.sorted { lhs, rhs in
            let lhsIndex = layerIndexForID(lhs)
            let rhsIndex = layerIndexForID(rhs)
            if lhsIndex != rhsIndex {
                return lhsIndex > rhsIndex
            }
            let lhsRank = selectionRank[lhs] ?? fallbackRank
            let rhsRank = selectionRank[rhs] ?? fallbackRank
            if lhsRank != rhsRank {
                return lhsRank > rhsRank
            }
            return lhs > rhs
        }
    }

    /// Enforces deterministic camera Z-order within each window level so lower `layerIndex`
    /// values always float strictly above higher `layerIndex` values.
    private func applyCameraZOrder() {
        guard state.showCameraOverlay, cameraOverlayPanels.count > 1 else { return }

        var groupsByLevel: [Int: [String]] = [:]
        for (cameraID, panel) in cameraOverlayPanels where panel.isVisible && panel.windowNumber > 0 {
            groupsByLevel[panel.level.rawValue, default: []].append(cameraID)
        }

        let selectionOrder = state.selectedCameraIDs
        for cameraIDs in groupsByLevel.values where cameraIDs.count > 1 {
            let backToFront = Self.backToFrontCameraOrder(
                cameraIDs: cameraIDs,
                layerIndexForID: { [state] id in state.profile(for: id).layerIndex },
                selectionOrder: selectionOrder
            )
            guard let firstID = backToFront.first,
                  var belowWindowNumber = cameraOverlayPanels[firstID]?.windowNumber,
                  belowWindowNumber > 0 else {
                continue
            }
            for cameraID in backToFront.dropFirst() {
                guard let panel = cameraOverlayPanels[cameraID], panel.windowNumber > 0 else { continue }
                panel.order(.above, relativeTo: belowWindowNumber)
                belowWindowNumber = panel.windowNumber
            }
        }
    }

    private func tuckCameraToNearestEdge(for cameraID: String, animated: Bool) {
        guard let panel = cameraOverlayPanels[cameraID], !panel.isTucked else { return }
        let profile = state.profile(for: cameraID)
        guard profile.shiftOptionClickToTuck else { return }

        let referenceFrame = panel.isFullScreen ? (panel.preFullScreenFrame ?? panel.frame) : panel.frame
        let center = NSPoint(x: referenceFrame.midX, y: referenceFrame.midY)
        guard let targetScreen = cameraTargetScreen(containing: center, panelScreen: panel.screen) else { return }

        let fallbackEdge = profile.preferredTuckEdge(in: targetScreen.visibleFrame)
        let nearestEdge = CameraTuckEdge.nearestTuckEdge(
            for: referenceFrame,
            in: targetScreen.visibleFrame,
            fallback: fallbackEdge
        )
        // M7: refuse (or redirect to the opposite outer edge) tucks onto a seam shared with another display.
        guard let edge = Self.safeTuckEdge(
            preferred: nearestEdge,
            allowOpposite: true,
            panelFrame: referenceFrame,
            screenFrame: targetScreen.frame,
            allScreenFrames: NSScreen.screens.map(\.frame)
        ) else {
            NSSound.beep()
            return
        }

        if panel.isFullScreen {
            panel.exitFullScreen(
                fallbackVisibleFrame: targetScreen.visibleFrame,
                expectedSize: profile.overlaySize,
                animated: false
            )
        }

        panel.tuck(to: edge, in: targetScreen.visibleFrame, animated: animated)
        applyCameraZOrder()
    }

    /// M7: resolves the display a camera belongs to across user-ENABLED displays only, preferring the
    /// enabled display containing `point`, then the panel's current (enabled) screen, then the preferred
    /// enabled screen. Falls back to any screen only when no display is enabled at all.
    private func cameraTargetScreen(containing point: NSPoint, panelScreen: NSScreen?) -> NSScreen? {
        let enabled = enabledScreens()
        if let hit = enabled.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return hit
        }
        if let panelScreen {
            let panelID = DisplayInfo.displayID(for: panelScreen)
            if let match = enabled.first(where: { DisplayInfo.displayID(for: $0) == panelID }) {
                return match
            }
        }
        if !enabled.isEmpty {
            // Nearest enabled display to `point` keeps the camera close to where it was.
            return enabled.min { lhs, rhs in
                Self.squaredDistance(from: point, to: lhs.frame) < Self.squaredDistance(from: point, to: rhs.frame)
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    nonisolated private static func squaredDistance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    /// `true` when another display physically borders `screenFrame` on `edge` within the vertical span
    /// of `panelFrame` (a tucked panel's off-screen portion would protrude onto that neighbour).
    nonisolated static func tuckEdgeHasNeighbor(
        _ edge: CameraTuckEdge,
        panelFrame: NSRect,
        screenFrame: NSRect,
        allScreenFrames: [NSRect]
    ) -> Bool {
        let tolerance: CGFloat = 4
        return allScreenFrames.contains { other in
            guard other != screenFrame else { return false }
            let verticalOverlap = min(other.maxY, panelFrame.maxY) - max(other.minY, panelFrame.minY)
            guard verticalOverlap > 0 else { return false }
            switch edge {
            case .left:
                return abs(other.maxX - screenFrame.minX) <= tolerance
            case .right:
                return abs(other.minX - screenFrame.maxX) <= tolerance
            }
        }
    }

    /// Returns `preferred` when it is an outer (non-shared) edge, otherwise the opposite edge when
    /// `allowOpposite` and that one is outer, otherwise `nil` (refuse the tuck).
    nonisolated static func safeTuckEdge(
        preferred: CameraTuckEdge,
        allowOpposite: Bool,
        panelFrame: NSRect,
        screenFrame: NSRect,
        allScreenFrames: [NSRect]
    ) -> CameraTuckEdge? {
        if !tuckEdgeHasNeighbor(preferred, panelFrame: panelFrame, screenFrame: screenFrame, allScreenFrames: allScreenFrames) {
            return preferred
        }
        guard allowOpposite else { return nil }
        let opposite: CameraTuckEdge = (preferred == .left) ? .right : .left
        if !tuckEdgeHasNeighbor(opposite, panelFrame: panelFrame, screenFrame: screenFrame, allScreenFrames: allScreenFrames) {
            return opposite
        }
        return nil
    }

    private func toggleCameraFullScreen(for cameraID: String, animated: Bool) {
        guard let panel = cameraOverlayPanels[cameraID] else { return }
        let profile = state.profile(for: cameraID)

        if panel.isFullScreen {
            let fallbackScreen = panel.screen ?? preferredEnabledScreen() ?? NSScreen.main ?? NSScreen.screens.first
            panel.exitFullScreen(
                fallbackVisibleFrame: fallbackScreen?.visibleFrame,
                expectedSize: profile.overlaySize,
                animated: animated
            )
        } else {
            guard profile.optionDoubleClickFullScreen, !panel.isTucked else { return }
            // Exit full-screen on any other active camera so two full-screen feeds never stack.
            for (otherID, otherPanel) in cameraOverlayPanels where otherID != cameraID && otherPanel.isFullScreen {
                let otherProfile = state.profile(for: otherID)
                let otherScreen = otherPanel.screen ?? preferredEnabledScreen() ?? NSScreen.main ?? NSScreen.screens.first
                otherPanel.exitFullScreen(
                    fallbackVisibleFrame: otherScreen?.visibleFrame,
                    expectedSize: otherProfile.overlaySize,
                    animated: animated
                )
            }
            let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            guard let targetScreen = cameraTargetScreen(containing: center, panelScreen: panel.screen) else { return }
            panel.enterFullScreen(in: targetScreen.frame, animated: animated)
        }
        // H14: full-screen state feeds `targetWindowLevel(isFullScreen:)`, so re-apply levels now
        // (a full-screen camera must never drop below `.statusBar` / the menu bar).
        _ = applyEffectiveCameraWindowLevels(optionKeyHeld: NSEvent.modifierFlags.contains(.option))
        evaluateCameraHoverState()
        applyCameraZOrder()
    }

    private func handleCameraContextMenuAction(_ action: CameraContextMenuAction, for cameraID: String) {
        switch action {
        case .cycleCorner:
            cameraOverlayPanels[cameraID]?.clearTuckState()
            cameraOverlayPanels[cameraID]?.clearFullScreenState()
            state.cycleCameraPosition(for: cameraID)
        case .snapTo(let position):
            cameraOverlayPanels[cameraID]?.clearTuckState()
            cameraOverlayPanels[cameraID]?.clearFullScreenState()
            state.snapCamera(cameraID, to: position)
        case .setLayerIndex(let index):
            var profile = state.profile(for: cameraID)
            profile.layerIndex = index
            state.setProfile(profile, for: cameraID)
        case .tuck(let requestedEdge):
            guard let panel = cameraOverlayPanels[cameraID] else { return }
            let referenceFrame = panel.isFullScreen ? (panel.preFullScreenFrame ?? panel.frame) : panel.frame
            let center = NSPoint(x: referenceFrame.midX, y: referenceFrame.midY)
            guard let screen = cameraTargetScreen(containing: center, panelScreen: panel.screen) else { return }
            // M7: an explicitly requested edge that borders another display is refused (no silent redirect).
            guard let edge = Self.safeTuckEdge(
                preferred: requestedEdge,
                allowOpposite: false,
                panelFrame: referenceFrame,
                screenFrame: screen.frame,
                allScreenFrames: NSScreen.screens.map(\.frame)
            ) else {
                NSSound.beep()
                return
            }
            if panel.isFullScreen {
                let profile = state.profile(for: cameraID)
                let fallbackScreen = panel.screen ?? preferredEnabledScreen() ?? NSScreen.main ?? NSScreen.screens.first
                panel.exitFullScreen(
                    fallbackVisibleFrame: fallbackScreen?.visibleFrame,
                    expectedSize: profile.overlaySize,
                    animated: false
                )
            }
            panel.tuck(to: edge, in: screen.visibleFrame, animated: true)
        case .untuck:
            cameraOverlayPanels[cameraID]?.untuck(animated: true)
        case .toggleFullScreen:
            toggleCameraFullScreen(for: cameraID, animated: true)
        case .setEdgeStyle(let style):
            var profile = state.profile(for: cameraID)
            profile.edgeStyle = style
            state.setProfile(profile, for: cameraID)
        case .setShape(let shape):
            var profile = state.profile(for: cameraID)
            profile.shape = shape
            state.setProfile(profile, for: cameraID)
        case .setAspectRatio(let ratio):
            var profile = state.profile(for: cameraID)
            profile.aspectRatio = ratio
            state.setProfile(profile, for: cameraID)
        case .setHoverBehavior(let behavior):
            var profile = state.profile(for: cameraID)
            profile.hoverBehavior = behavior
            state.setProfile(profile, for: cameraID)
        case .toggleMirror:
            var profile = state.profile(for: cameraID)
            profile.isMirrored.toggle()
            state.setProfile(profile, for: cameraID)
        case .hideThisCamera:
            if state.enabledCameraIDs.count > 1 {
                state.setCameraEnabled(false, for: cameraID)
            } else {
                state.showCameraOverlay = false
            }
        case .hideAllCameras:
            state.showCameraOverlay = false
        }
    }

    // MARK: - Synchronization

    /// The toolbar panel is shown only when the overlay is visible AND the user explicitly toggled it on.
    var shouldShowToolbarPanel: Bool {
        state.isOverlayVisible && state.isToolbarVisible
    }

    private func syncToolbarVisibility() {
        guard shouldShowToolbarPanel,
              let screen = preferredEnabledScreen() else {
            retireToolbarPanel()
            return
        }

        let created = ensureToolbarPanel()
        guard let toolbarPanel else { return }
        let wasVisible = toolbarPanel.isVisible
        applyChromeCaptureExclusion()
        if !wasVisible || !screen.frame.intersects(toolbarPanel.frame) {
            toolbarPanel.positionAtBottomCenter(of: screen)
        } else {
            toolbarPanel.clampToVisibleFrame(fallbackScreen: screen)
        }
        toolbarPanel.orderFrontRegardless()
        if created || !wasVisible {
            // H2: a new toolbar CGWindowID exists — let an active recording refresh its content filter.
            onChromeWindowsChanged?()
        }
    }

    private func syncAllCanvases() {
        let cursorLocation = NSEvent.mouseLocation
        for entry in canvasPanels.values {
            entry.panel.updateLevel(for: state.boardMode)
            entry.view.syncBoardMode()
            entry.view.syncToolAndFocusState(cursorScreenPoint: cursorLocation)
        }
        if state.isOverlayVisible {
            syncToolbarVisibility()
        }
        syncCameraWindowLevels()
        syncFocusGlobalMouseMonitor()
        if state.isOverlayVisible {
            applyActiveCursorNowAndNextTick()
        }
    }

    private func syncVisualConfig() {
        for entry in canvasPanels.values {
            entry.view.syncVisualConfig()
        }
        if state.isOverlayVisible {
            applyActiveCursorNowAndNextTick()
        }
    }

    private func syncFocusAppearanceOnly() {
        for entry in canvasPanels.values {
            entry.view.syncFocusAppearanceOnly()
        }
    }

    // MARK: - Canvas Commands

    private func clearAllCanvases() {
        for entry in canvasPanels.values {
            entry.view.clearAll(recordUndo: true)
        }
        refreshHistoryState(scheduleAutoSave: true)
    }

    var hasBoardStrokes: Bool {
        canvasPanels.values.contains { $0.view.hasBoardStrokes }
    }

    /// H4: board strokes from EVERY display's canvas (secondary monitors, Sidecar), in a deterministic
    /// display order. Never short-circuits on the active display, which silently dropped other displays.
    func collectBoardStrokes() -> [CommittedStroke] {
        orderedCanvasViews().flatMap { $0.boardStrokes }
    }

    /// H4: board fills from EVERY display's canvas, independent of where strokes live.
    func collectBoardFills() -> [CommittedFill] {
        orderedCanvasViews().flatMap { $0.boardFills }
    }

    /// Canvas views ordered deterministically: the active display first, then the rest by display ID.
    private func orderedCanvasViews() -> [AnnotationCanvasView] {
        let activeID = lastActiveDisplayID.flatMap { canvasPanels[$0] != nil ? $0 : nil }
        let sortedIDs = canvasPanels.keys.sorted { lhs, rhs in
            if lhs == activeID { return rhs != activeID }
            if rhs == activeID { return false }
            return lhs < rhs
        }
        return sortedIDs.compactMap { canvasPanels[$0]?.view }
    }

    func captureBoardScene() {
        guard let canvas = activeCanvasView() else { return }
        if state.boardMode == .transparent {
            state.refreshSystemAppearance(applyIfBoardActive: false)
            state.setBoardMode(state.preferredBoardStyle, ensureVisible: true, updatePreference: false)
        }
        let center = canvas.currentBoardWorldCenter
        let scene = BoardScene(
            name: "Scene \(state.boardScenes.count + 1)",
            centerX: Double(center.x),
            centerY: Double(center.y),
            scale: 1.0
        )
        state.boardScenes.append(scene)
        activeBoardSceneIndex = state.boardScenes.count - 1
        boardMutationGeneration &+= 1
        scheduleWhiteboardAutoSave()
    }

    func navigateToBoardScene(id: UUID) {
        guard let idx = state.boardScenes.firstIndex(where: { $0.id == id }) else { return }
        activeBoardSceneIndex = idx
        let scene = state.boardScenes[idx]
        if state.boardMode == .transparent {
            state.refreshSystemAppearance(applyIfBoardActive: false)
            state.setBoardMode(state.preferredBoardStyle, ensureVisible: true, updatePreference: false)
        } else if !state.isOverlayVisible {
            showOverlay()
        }
        let targetCenter = CGPoint(x: scene.centerX, y: scene.centerY)
        for entry in canvasPanels.values {
            entry.view.centerBoard(on: targetCenter)
        }
    }

    func navigateToAdjacentBoardScene(delta: Int) {
        let count = state.boardScenes.count
        guard count > 0 else { return }
        let base = (0..<count).contains(activeBoardSceneIndex) ? activeBoardSceneIndex : (delta > 0 ? -1 : 0)
        let nextIndex = (base + delta + count) % count
        navigateToBoardScene(id: state.boardScenes[nextIndex].id)
    }

    func deleteBoardScene(id: UUID) {
        let previousCount = state.boardScenes.count
        state.boardScenes.removeAll { $0.id == id }
        guard state.boardScenes.count != previousCount else { return }
        if activeBoardSceneIndex >= state.boardScenes.count {
            activeBoardSceneIndex = state.boardScenes.count - 1
        }
        boardMutationGeneration &+= 1
        scheduleWhiteboardAutoSave()
    }

    func clearWhiteboard(recordUndo: Bool = false, saveBeforeClearing: Bool = true) {
        pendingWhiteboardAutoSave?.cancel()
        pendingWhiteboardAutoSave = nil

        if saveBeforeClearing {
            // Save the completed session into its existing .wb file before clearing,
            // then rotate so the next whiteboard session gets a fresh filename.
            flushWhiteboardAutoSave(rotateSession: true)
        }
        state.boardScenes.removeAll()
        for entry in canvasPanels.values {
            entry.view.clearBoard(recordUndo: recordUndo)
        }
        // The cleared board has nothing left to persist into the (rotated) session.
        persistedBoardGeneration = syncBoardMutationGeneration()
        hasPersistedCurrentWhiteboardSession = false
        refreshHistoryState(scheduleAutoSave: false)
    }

    /// H5: folds every canvas's `boardContentGeneration` into the monotonic `boardMutationGeneration`
    /// and returns it. Detects board mutations regardless of the currently displayed `boardMode`.
    @discardableResult
    private func syncBoardMutationGeneration() -> UInt64 {
        var changed = false
        for (id, entry) in canvasPanels {
            let viewID = ObjectIdentifier(entry.view)
            let generation = entry.view.boardContentGeneration
            if let seen = observedBoardContentGenerations[id], seen.view == viewID {
                if seen.generation != generation { changed = true }
            } else if generation != 0 {
                changed = true
            }
            observedBoardContentGenerations[id] = (viewID, generation)
        }
        if changed {
            boardMutationGeneration &+= 1
        }
        return boardMutationGeneration
    }

    /// `true` while board strokes/fills/scenes changed since the last CONFIRMED `.wb` write.
    var hasUnsavedBoardChanges: Bool {
        syncBoardMutationGeneration() != persistedBoardGeneration
    }

    private var hasBoardContentToSave: Bool {
        hasBoardStrokes || !state.boardScenes.isEmpty
    }

    private func makeWhiteboardSnapshot() -> WhiteboardWBExporter.WBSnapshot? {
        let strokes = collectBoardStrokes()
        let fills = collectBoardFills()
        let scenes = state.boardScenes
        guard !strokes.isEmpty || !fills.isEmpty || !scenes.isEmpty else { return nil }
        let exportMode: BoardMode = (state.boardMode == .transparent) ? state.preferredBoardStyle : state.boardMode
        return WhiteboardWBExporter.makeSnapshot(
            strokes: strokes,
            fills: fills,
            boardMode: exportMode,
            palette: state.palette(for: exportMode),
            scenes: scenes
        )
    }

    func scheduleWhiteboardAutoSave() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard state.whiteboardAutoSaveEnabled, hasUnsavedBoardChanges, hasBoardContentToSave else { return }

        pendingWhiteboardAutoSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.performAsyncWhiteboardAutoSave()
        }
        pendingWhiteboardAutoSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Writes the current board to the session `.wb` file on `autoSaveQueue`. The board is marked persisted
    /// ONLY after the write is confirmed, and only up to the generation that was actually written.
    func performAsyncWhiteboardAutoSave() {
        pendingWhiteboardAutoSave = nil
        guard state.whiteboardAutoSaveEnabled else { return }
        let generation = syncBoardMutationGeneration()
        guard generation != persistedBoardGeneration else { return }

        guard let snapshot = makeWhiteboardSnapshot() else {
            if !hasBoardContentToSave {
                persistedBoardGeneration = generation
            }
            return
        }

        let fileName = currentWhiteboardSessionFileName ?? WhiteboardWBExporter.defaultFileName()
        currentWhiteboardSessionFileName = fileName
        let fileURL = state.resolvedWhiteboardSaveDirectoryURL.appendingPathComponent(fileName)
        let writer = whiteboardSnapshotWriter

        autoSaveQueue.async { [weak self] in
            let ok = writer(snapshot, fileURL)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.currentWhiteboardSessionFileName == fileName else { return }
                    if ok {
                        self.hasPersistedCurrentWhiteboardSession = true
                        self.persistedBoardGeneration = max(self.persistedBoardGeneration, generation)
                    } else {
                        DiagnosticLogger.shared.log("whiteboard", "autoSaveFailed", details: "file=\(fileName)")
                    }
                }
            }
        }
    }

    @discardableResult
    func flushWhiteboardAutoSave(rotateSession: Bool = false) -> URL? {
        pendingWhiteboardAutoSave?.cancel()
        pendingWhiteboardAutoSave = nil

        // Drain any in-flight background write so disk state is consistent before returning or rotating.
        // Its main-thread completion may not have run yet, so `persistedBoardGeneration` can only lag
        // (never lead) — a lag merely causes a redundant synchronous rewrite below, never a skipped one.
        autoSaveQueue.sync {}
        let generation = syncBoardMutationGeneration()

        guard state.whiteboardAutoSaveEnabled else {
            if rotateSession {
                currentWhiteboardSessionFileName = nil
                hasPersistedCurrentWhiteboardSession = false
                persistedBoardGeneration = generation
            }
            return nil
        }

        guard let snapshot = makeWhiteboardSnapshot() else {
            if !hasBoardContentToSave {
                persistedBoardGeneration = generation
            }
            if rotateSession {
                currentWhiteboardSessionFileName = nil
                hasPersistedCurrentWhiteboardSession = false
            }
            return nil
        }

        let fileName = currentWhiteboardSessionFileName ?? WhiteboardWBExporter.defaultFileName()
        currentWhiteboardSessionFileName = fileName
        let fileURL = state.resolvedWhiteboardSaveDirectoryURL.appendingPathComponent(fileName)

        let ok: Bool
        if generation == persistedBoardGeneration && hasPersistedCurrentWhiteboardSession
            && FileManager.default.fileExists(atPath: fileURL.path) {
            ok = true
        } else {
            ok = whiteboardSnapshotWriter(snapshot, fileURL)
            if ok {
                persistedBoardGeneration = generation
                hasPersistedCurrentWhiteboardSession = true
            }
        }

        if rotateSession {
            currentWhiteboardSessionFileName = nil
            hasPersistedCurrentWhiteboardSession = false
        }
        return ok ? fileURL : nil
    }

    @discardableResult
    func saveWhiteboardAsPDF() -> Bool {
        saveWhiteboardAsWB()
    }

    @discardableResult
    func saveWhiteboardAsWB() -> Bool {
        let strokes = collectBoardStrokes()
        let fills = collectBoardFills()
        let scenes = state.boardScenes
        guard !strokes.isEmpty || !fills.isEmpty || !scenes.isEmpty else { return false }

        let wasOverlayVisible = state.isOverlayVisible
        if wasOverlayVisible {
            hideOverlay(suppressAutoClear: true)
        }

        let saved = WhiteboardWBExporter.presentSavePanel(
            strokes: strokes,
            fills: fills,
            scenes: scenes,
            directoryURL: state.resolvedWhiteboardSaveDirectoryURL
        )

        if wasOverlayVisible {
            showOverlay()
        }
        return saved
    }

    private func undoActiveCanvas() {
        var performed = false
        if let target = activeCanvasView(), target.canUndo {
            target.undo()
            performed = true
        } else if let anyUndoable = canvasPanels.values.first(where: { $0.view.canUndo })?.view {
            anyUndoable.undo()
            performed = true
        }
        refreshHistoryState(scheduleAutoSave: performed)
    }

    private func redoActiveCanvas() {
        var performed = false
        if let target = activeCanvasView(), target.canRedo {
            target.redo()
            performed = true
        } else if let anyRedoable = canvasPanels.values.first(where: { $0.view.canRedo })?.view {
            anyRedoable.redo()
            performed = true
        }
        refreshHistoryState(scheduleAutoSave: performed)
    }

    private func activeCanvasView() -> AnnotationCanvasView? {
        if let id = lastActiveDisplayID, let entry = canvasPanels[id] {
            return entry.view
        }
        if let screen = preferredEnabledScreen(), let entry = canvasPanels[DisplayInfo.displayID(for: screen)] {
            return entry.view
        }
        return canvasPanels.values.first?.view
    }

    private func refreshHistoryState(scheduleAutoSave: Bool = false) {
        let hasStrokes = canvasPanels.values.contains { $0.view.hasStrokes }
        let hasBoardStrokes = canvasPanels.values.contains { $0.view.hasBoardStrokes }
        let canUndo = canvasPanels.values.contains { $0.view.canUndo }
        let canRedo = canvasPanels.values.contains { $0.view.canRedo }

        if state.hasStrokes != hasStrokes { state.hasStrokes = hasStrokes }
        if state.hasBoardStrokes != hasBoardStrokes { state.hasBoardStrokes = hasBoardStrokes }
        if state.canUndo != canUndo { state.canUndo = canUndo }
        if state.canRedo != canRedo { state.canRedo = canRedo }

        // Always fold canvas generations in so board mutations are never missed (H5).
        let hasUnsaved = hasUnsavedBoardChanges
        if scheduleAutoSave && hasUnsaved && (hasBoardStrokes || !state.boardScenes.isEmpty) {
            scheduleWhiteboardAutoSave()
        }
    }

    // MARK: - Keyboard Shortcuts on Active Overlay

    private func handleCanvasKeyEvent(_ event: NSEvent, on displayID: CGDirectDisplayID) -> Bool {
        lastActiveDisplayID = displayID
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if state.shortcut(for: .toggleAppEnabled).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.toggleAppEnabled()
            return true
        }
        if state.shortcut(for: .openSettings).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.onOpenSettings?()
            return true
        }
        if state.shortcut(for: .quit).matches(event: event) {
            guard !event.isARepeat else { return true }
            NSApplication.shared.terminate(nil)
            return true
        }
        if state.shortcut(for: .pen).matches(event: event) {
            state.selectTool(.pen)
            return true
        }
        if state.shortcut(for: .sharpie).matches(event: event) {
            state.selectTool(.sharpie)
            return true
        }
        if state.shortcut(for: .fill).matches(event: event) {
            state.selectTool(.fill)
            return true
        }
        if state.shortcut(for: .eraser).matches(event: event) {
            state.selectTool(.eraser)
            return true
        }
        if state.shortcut(for: .select).matches(event: event) {
            state.selectTool(.select)
            return true
        }
        if state.shortcut(for: .focus).matches(event: event) {
            guard !event.isARepeat, state.boardMode == .transparent else { return true }
            DiagnosticLogger.shared.log("overlay", "keyShortcut", details: "action=focus keyCode=\(event.keyCode) display=\(displayID)")
            state.toggleFocus()
            return true
        }
        if state.shortcut(for: .toggleBoard).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.toggleBoardMode()
            return true
        }
        if state.shortcut(for: .cycleBoardPattern).matches(event: event) {
            if state.boardMode != .transparent {
                guard !event.isARepeat else { return true }
                state.cycleBoardPattern()
                return true
            }
        }
        if state.shortcut(for: .captureScene).matches(event: event) {
            guard !event.isARepeat else { return true }
            captureBoardScene()
            return true
        }
        if state.shortcut(for: .toggleToolbar).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.toggleToolbar()
            return true
        }
        if state.shortcut(for: .clearCanvas).matches(event: event) {
            guard !event.isARepeat else { return true }
            clearAllCanvases()
            return true
        }
        if state.shortcut(for: .toggleCamera).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.toggleCameraOverlay()
            return true
        }
        if state.shortcut(for: .cycleCameraPosition).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.cycleAllCameraPositions()
            return true
        }
        if state.shortcut(for: .toggleRecording).matches(event: event) {
            guard !event.isARepeat else { return true }
            state.toggleRecording()
            return true
        }

        if flags.contains(.command) {
            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return false }
            if chars == "z" {
                if flags.contains(.shift) {
                    redoActiveCanvas()
                } else {
                    undoActiveCanvas()
                }
                return true
            }
            return false
        }

        if event.keyCode == UInt16(kVK_Escape) {
            if let active = activeCanvasView(), active.hasSelection {
                active.clearSelection()
                return true
            }
            DiagnosticLogger.shared.log("overlay", "keyShortcut", details: "action=escapeHide display=\(displayID)")
            hideOverlay(suppressAutoClear: false)
            return true
        }

        if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            guard !event.isARepeat else { return true }
            if let active = activeCanvasView(), active.deleteSelectedStrokes() {
                refreshHistoryState(scheduleAutoSave: true)
                return true
            }
            clearAllCanvases()
            return true
        }

        if event.keyCode == UInt16(kVK_Tab) && flags.isEmpty {
            guard !event.isARepeat else { return true }
            state.toggleToolbar()
            return true
        }

        // L7: only plain / Shift-modified `-` `=` adjust pen width; ⌃/⌥ chords must fall through
        // (`.numericPad` / `.function` are hardware flags on keypad keys, not user modifiers).
        let userModifiers = flags.subtracting([.numericPad, .function, .capsLock])
        if userModifiers.isEmpty || userModifiers == .shift {
            if event.keyCode == UInt16(kVK_ANSI_Equal) || event.keyCode == UInt16(kVK_ANSI_KeypadPlus) {
                state.increasePenWidth()
                return true
            }
            if event.keyCode == UInt16(kVK_ANSI_Minus) || event.keyCode == UInt16(kVK_ANSI_KeypadMinus) {
                state.decreasePenWidth()
                return true
            }
        }

        guard flags.isEmpty || flags == .shift,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }

        if let digit = Int(key), (1...9).contains(digit) {
            return state.selectColor(numberKey: digit)
        }

        switch key {
        case "0":
            if state.boardMode != .transparent {
                for entry in canvasPanels.values {
                    entry.view.resetBoardPan()
                }
                return true
            }
            return false
        case "+", "=":
            state.increasePenWidth()
            return true
        case "-", "_":
            state.decreasePenWidth()
            return true
        case ",":
            if state.boardMode != .transparent && !state.boardScenes.isEmpty {
                navigateToAdjacentBoardScene(delta: -1)
                return true
            }
            return false
        case ".":
            if state.boardMode != .transparent && !state.boardScenes.isEmpty {
                navigateToAdjacentBoardScene(delta: 1)
                return true
            }
            return false
        case "[":
            if state.activeTool == .focus {
                state.adjustFocusRadius(by: -18)
                return true
            }
            return false
        case "]":
            if state.activeTool == .focus {
                state.adjustFocusRadius(by: 18)
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: - Screen Utilities

    private func enabledScreens() -> [NSScreen] {
        NSScreen.screens.filter { screen in
            let id = DisplayInfo.persistentIdentifier(for: DisplayInfo.displayID(for: screen))
            return state.isDisplayEnabled(id)
        }
    }

    private func preferredEnabledScreen() -> NSScreen? {
        let enabled = enabledScreens()
        guard !enabled.isEmpty else { return nil }
        if let cursorScreen = screenContainingCursor(),
           enabled.contains(where: { DisplayInfo.displayID(for: $0) == DisplayInfo.displayID(for: cursorScreen) }) {
            return cursorScreen
        }
        return enabled.first
    }

    private func screenContainingCursor() -> NSScreen? {
        let pt = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pt, $0.frame, false) }
    }
}
