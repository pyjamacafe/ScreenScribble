import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Orchestrates per-display CanvasPanels (only on user-enabled displays), the opt-in floating Liquid Glass
/// ToolbarPanel, the independent KeyCastr-style KeystrokeHUDPanel, global hotkeys, and zero-CPU idle sleep.
@MainActor
final class OverlayWindowManager {
    private enum HotkeyID {
        static let toggleOverlay: UInt32 = 1
        static let toggleKeystrokes: UInt32 = 2
        static let toggleCamera: UInt32 = 3
        static let cycleCameraPosition: UInt32 = 4
        static let toggleRecording: UInt32 = 5
    }

    let state: SessionState
    let keystrokeMonitor = KeystrokeMonitor()
    let keystrokeStore = KeystrokeHUDStore()
    let cameraCaptureManager = CameraCaptureManager()

    private let hotkeyManager = HotkeyManager()

    private var canvasPanels: [CGDirectDisplayID: (panel: CanvasPanel, view: AnnotationCanvasView)] = [:]
    private var boardBackdropPanels: [CGDirectDisplayID: BoardBackdropPanel] = [:]
    private var toolbarPanel: ToolbarPanel?
    private var keystrokeHUDPanel: KeystrokeHUDPanel?
    private var cameraOverlayPanels: [String: CameraOverlayPanel] = [:]
    private var cameraHoverMouseMonitor: Any?
    private var cameraHoverLocalMouseMonitor: Any?
    private var cameraHoverFlagsMonitor: Any?
    private var cameraHoverLocalFlagsMonitor: Any?
    private var lastCameraHoverEvalTime: CFTimeInterval = 0
    private var pendingCameraHoverFlush: DispatchWorkItem?
    private static let cameraHoverCoalesceInterval: CFTimeInterval = 1.0 / 30.0
    private var hudOrderOutTask: Task<Void, Never>?
    private var lastActiveDisplayID: CGDirectDisplayID?
    private var screenObserver: NSObjectProtocol?
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?
    private var isMenuTracking: Bool = false
    private var activeBoardSceneIndex: Int = -1
    private var focusGlobalMouseMonitor: Any?
    private var lastGlobalFocusDispatchTime: CFTimeInterval = 0
    private var pendingGlobalFocusPoint: (point: NSPoint, timestamp: TimeInterval)?
    private var pendingGlobalFocusFlush: DispatchWorkItem?
    private static let focusCoalesceInterval: CFTimeInterval = 1.0 / 60.0
    private var currentWhiteboardSessionFileName: String?
    private var pendingWhiteboardAutoSave: DispatchWorkItem?

    init(state: SessionState) {
        self.state = state
        wireStateCallbacks()
        observeScreenChanges()
        observeMenuTracking()
        if state.isAppEnabled {
            registerGlobalHotkeys()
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
        if let focusGlobalMouseMonitor {
            NSEvent.removeMonitor(focusGlobalMouseMonitor)
        }
        if let cameraHoverMouseMonitor {
            NSEvent.removeMonitor(cameraHoverMouseMonitor)
        }
        if let cameraHoverFlagsMonitor {
            NSEvent.removeMonitor(cameraHoverFlagsMonitor)
        }
        pendingGlobalFocusFlush?.cancel()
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
        state.onDisplaySelectionChanged = { [weak self] in self?.handleDisplaySelectionChanged() }
        state.onKeystrokesConfigChanged = { [weak self] in self?.syncKeystrokes(promptIfNeeded: true) }
        state.onCameraConfigChanged = { [weak self] in self?.syncCameraOverlay(promptIfNeeded: true) }
        state.onCameraPositionChanged = { [weak self] cameraID, animated in
            guard let self else { return }
            if let cameraID {
                self.cameraOverlayPanels[cameraID]?.clearTuckState()
            } else {
                for panel in self.cameraOverlayPanels.values {
                    panel.clearTuckState()
                }
            }
            self.updateCameraPanelPlacement(for: cameraID, animated: animated)
            self.evaluateCameraHoverState()
        }
        state.onAppEnabledChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.registerGlobalHotkeys()
            } else {
                self.hotkeyManager.unregisterAll()
            }
        }
        state.onHotkeyChanged = { [weak self] shortcut in
            guard let self, self.state.isAppEnabled else { return }
            self.hotkeyManager.register(id: HotkeyID.toggleOverlay, shortcut: shortcut) { [weak self] in
                DiagnosticLogger.shared.log("hotkey", "toggleOverlay", details: "shortcut=\(shortcut.displayString)")
                self?.toggleOverlay()
            }
        }
        state.onKeystrokesHotkeyChanged = { [weak self] shortcut in
            guard let self, self.state.isAppEnabled else { return }
            self.hotkeyManager.register(id: HotkeyID.toggleKeystrokes, shortcut: shortcut) { [weak self] in
                DiagnosticLogger.shared.log("hotkey", "toggleKeystrokes", details: "shortcut=\(shortcut.displayString)")
                self?.state.toggleKeystrokes()
            }
        }
        state.onCameraHotkeyChanged = { [weak self] shortcut in
            guard let self, self.state.isAppEnabled else { return }
            self.hotkeyManager.register(id: HotkeyID.toggleCamera, shortcut: shortcut) { [weak self] in
                DiagnosticLogger.shared.log("hotkey", "toggleCamera", details: "shortcut=\(shortcut.displayString)")
                self?.state.toggleCameraOverlay()
            }
        }
        state.onCameraCyclePositionHotkeyChanged = { [weak self] shortcut in
            guard let self, self.state.isAppEnabled else { return }
            self.hotkeyManager.register(id: HotkeyID.cycleCameraPosition, shortcut: shortcut) { [weak self] in
                DiagnosticLogger.shared.log("hotkey", "cycleCameraPosition", details: "shortcut=\(shortcut.displayString)")
                self?.state.cycleAllCameraPositions()
            }
        }
        state.onRecordingHotkeyChanged = { [weak self] shortcut in
            guard let self, self.state.isAppEnabled else { return }
            self.hotkeyManager.register(id: HotkeyID.toggleRecording, shortcut: shortcut) { [weak self] in
                DiagnosticLogger.shared.log("hotkey", "toggleRecording", details: "shortcut=\(shortcut.displayString)")
                self?.state.toggleRecording()
            }
        }
        keystrokeStore.onEntriesChanged = { [weak self] in
            self?.syncKeystrokeHUDPanel()
        }
        cameraCaptureManager.onDevicesChanged = { [weak self] in
            guard let self, self.state.showCameraOverlay else { return }
            self.syncCameraOverlay(promptIfNeeded: false)
        }
    }

    private func registerGlobalHotkeys() {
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
            Task { @MainActor in
                self?.handleDisplaySelectionChanged()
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
            Task { @MainActor [weak self] in
                self?.handleMenuTrackingChanged(active: true)
            }
        }
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMenuTrackingChanged(active: false)
            }
        }
    }

    private func handleMenuTrackingChanged(active: Bool) {
        guard isMenuTracking != active else { return }
        isMenuTracking = active
        guard state.isOverlayVisible else { return }

        if active {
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
            syncFocusGlobalMouseMonitor()
            applyActiveCursorNowAndNextTick()
        }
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
        reconcileScreens()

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
        stopFocusGlobalMouseMonitor()
        let shouldClear = !suppressAutoClear && state.autoClearOnHide

        for entry in canvasPanels.values {
            entry.view.prepareForHide(autoClear: shouldClear)
            entry.panel.orderOut(nil)
        }
        for backdrop in boardBackdropPanels.values {
            backdrop.orderOut(nil)
        }
        toolbarPanel?.orderOut(nil)
        syncCameraWindowLevels()
        refreshHistoryState()
    }

    // MARK: - Per-Display Reconciliation (Excluded Screens Have No Overlay)

    private func handleDisplaySelectionChanged() {
        reconcileScreens()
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
        let cursorLocation = NSEvent.mouseLocation

        for (displayID, entry) in canvasPanels {
            syncBoardBackdropPanel(for: displayID, panOffset: entry.view.boardPanOffset)
            entry.panel.ignoresMouseEvents = false
            entry.panel.updateLevel(for: state.boardMode)
            entry.view.syncBoardMode()
            entry.view.syncVisualConfig()

            if let preferredScreen, displayID == DisplayInfo.displayID(for: preferredScreen) {
                lastActiveDisplayID = displayID
                entry.panel.makeKeyAndOrderFront(nil)
            } else {
                entry.panel.orderFrontRegardless()
            }

            // Sync tool/focus/cursor AFTER the panel is ordered front so WindowServer registers
            // cursor rects on the mapped window immediately.
            entry.view.syncToolAndFocusState(cursorScreenPoint: cursorLocation)
        }

        syncFocusGlobalMouseMonitor()
        applyActiveCursorNowAndNextTick()
        syncCameraWindowLevels()
    }

    /// Global `.mouseMoved` monitor active ONLY while Focus spotlight is visible & interactive.
    /// Needed because `CanvasPanel` is a `.nonactivatingPanel` (ScreenScribble isn't the active app),
    /// so macOS delivers hover `mouseMoved` events globally rather than to the background window.
    /// Runs synchronously on MainActor (zero Task allocation per mouse event) and coalesces high-poll-rate
    /// bursts (>120Hz) so WindowServer & OBS ScreenCaptureKit are never flooded with redundant commits.
    private func syncFocusGlobalMouseMonitor() {
        let shouldMonitor = state.isOverlayVisible && state.activeTool == .focus && state.boardMode == .transparent && !isMenuTracking
        if shouldMonitor {
            guard focusGlobalMouseMonitor == nil else { return }
            focusGlobalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                let ts = event.timestamp
                let loc = NSEvent.mouseLocation
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.coalesceGlobalFocusMouseMoved(at: loc, timestamp: ts)
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.coalesceGlobalFocusMouseMoved(at: loc, timestamp: ts)
                    }
                }
            }
        } else {
            stopFocusGlobalMouseMonitor()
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
    }

    private func coalesceGlobalFocusMouseMoved(at screenPoint: NSPoint, timestamp: TimeInterval) {
        let now = CACurrentMediaTime()
        let elapsed = now - lastGlobalFocusDispatchTime
        if elapsed >= Self.focusCoalesceInterval {
            pendingGlobalFocusFlush?.cancel()
            pendingGlobalFocusFlush = nil
            pendingGlobalFocusPoint = nil
            lastGlobalFocusDispatchTime = now
            handleGlobalFocusMouseMoved(at: screenPoint, timestamp: timestamp)
            return
        }

        pendingGlobalFocusPoint = (screenPoint, timestamp)
        guard pendingGlobalFocusFlush == nil else { return }
        let delay = Self.focusCoalesceInterval - elapsed
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingGlobalFocusFlush = nil
            guard let pending = self.pendingGlobalFocusPoint else { return }
            self.pendingGlobalFocusPoint = nil
            self.lastGlobalFocusDispatchTime = CACurrentMediaTime()
            self.handleGlobalFocusMouseMoved(at: pending.point, timestamp: pending.timestamp)
        }
        pendingGlobalFocusFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleGlobalFocusMouseMoved(at screenPoint: NSPoint, timestamp: TimeInterval) {
        guard state.isOverlayVisible, state.activeTool == .focus else { return }
        for entry in canvasPanels.values {
            entry.view.handleGlobalFocusMouseMoved(screenPoint: screenPoint, timestamp: timestamp)
        }
    }

    /// Applies the active tool cursor immediately after panels are ordered front, and again after
    /// WindowServer finishes mapping the `.nonactivatingPanel` or dismissing a menu bar popup.
    private func applyActiveCursorNowAndNextTick() {
        let apply: @MainActor () -> Void = { [weak self] in
            guard let self, self.state.isOverlayVisible else { return }
            let loc = NSEvent.mouseLocation
            for entry in self.canvasPanels.values {
                entry.view.applyCursorIfPointerInside(cursorScreenPoint: loc)
            }
        }
        apply()
        DispatchQueue.main.async {
            apply()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            apply()
        }
    }

    private func reconcileScreens() {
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
            } else {
                let backdropPanel = BoardBackdropPanel(screenFrame: screen.frame)
                boardBackdropPanels[id] = backdropPanel

                let panel = CanvasPanel(screenFrame: screen.frame)
                let canvasView = AnnotationCanvasView(
                    frame: NSRect(origin: .zero, size: screen.frame.size),
                    state: state,
                    displayPersistentID: DisplayInfo.persistentIdentifier(for: id)
                )
                canvasView.usesExternalBoardBackdrop = true
                canvasView.onBoardBackdropChanged = { [weak self] panOffset in
                    self?.syncBoardBackdropPanel(for: id, panOffset: panOffset)
                }
                canvasView.autoresizingMask = [.width, .height]
                canvasView.onHistoryStateChanged = { [weak self] in
                    self?.lastActiveDisplayID = id
                    self?.refreshHistoryState()
                }
                panel.contentView = canvasView
                panel.onKeyDown = { [weak self] event in
                    self?.handleCanvasKeyEvent(event, on: id) ?? false
                }
                canvasPanels[id] = (panel, canvasView)
            }
        }

        // Safely retire panels for disconnected OR user-excluded displays (business as usual on excluded screens).
        for (id, entry) in canvasPanels where !activeIDs.contains(id) {
            entry.view.prepareForHide(autoClear: true)
            entry.panel.orderOut(nil)
            entry.panel.contentView = nil
            entry.panel.close()
            canvasPanels.removeValue(forKey: id)
            if let backdrop = boardBackdropPanels.removeValue(forKey: id) {
                backdrop.orderOut(nil)
                backdrop.contentView = nil
                backdrop.close()
            }
        }
        refreshHistoryState()
    }

    private func ensureToolbarPanel() {
        guard toolbarPanel == nil else { return }
        toolbarPanel = ToolbarPanel(state: state)
    }

    /// Returns ScreenScribble chrome window IDs to exclude from `SCContentFilter` recordings
    /// (floating toolbar when `recordingHideToolbar` is on, plus titled utility windows like Settings/Updater),
    /// while keeping annotations (`CanvasPanel`), boards (`BoardBackdropPanel`), `KeystrokeHUDPanel`, and `CameraOverlayPanel` visible.
    func recordingExcludedWindowNumbers() -> Set<CGWindowID> {
        var excluded = Set<CGWindowID>()
        if state.recordingHideToolbar {
            ensureToolbarPanel()
            if let num = toolbarPanel?.windowNumber, num > 0 {
                excluded.insert(CGWindowID(num))
            }
        }
        for window in NSApplication.shared.windows {
            if window is CanvasPanel || window is BoardBackdropPanel || window is KeystrokeHUDPanel || window is CameraOverlayPanel || window is ToolbarPanel {
                continue
            }
            if window.styleMask.contains(.titled), window.windowNumber > 0 {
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
            if KeystrokeMonitor.isScreenScribbleShortcut(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                isOverlayVisible: self.state.isOverlayVisible,
                shortcuts: self.state.shortcuts
            ) {
                return true
            }
            return KeystrokeMonitor.isIgnoredKeystroke(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                ignoredShortcuts: self.state.ignoredKeystrokeShortcuts
            )
        }

        if state.showKeystrokes {
            if !keystrokeMonitor.isRunning {
                keystrokeMonitor.start(promptIfNeeded: promptIfNeeded) { [weak self] label in
                    guard let self, self.state.showKeystrokes else { return }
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
            keystrokeHUDPanel?.orderOut(nil)
        }
    }

    private func syncKeystrokeHUDPanel() {
        guard state.showKeystrokes else {
            hudOrderOutTask?.cancel()
            hudOrderOutTask = nil
            keystrokeHUDPanel?.orderOut(nil)
            return
        }

        if keystrokeStore.entries.isEmpty {
            // Delay orderOut slightly so the final keystroke pill completes its graceful fade/slide exit animation.
            hudOrderOutTask?.cancel()
            hudOrderOutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(420))
                guard !Task.isCancelled, let self, self.keystrokeStore.entries.isEmpty else { return }
                self.keystrokeHUDPanel?.orderOut(nil)
            }
            return
        }

        hudOrderOutTask?.cancel()
        hudOrderOutTask = nil

        if keystrokeHUDPanel == nil {
            keystrokeHUDPanel = KeystrokeHUDPanel(state: state, store: keystrokeStore)
        }

        guard let panel = keystrokeHUDPanel,
              let screen = preferredEnabledScreen() ?? screenContainingCursor() ?? NSScreen.main ?? NSScreen.screens.first else {
            keystrokeHUDPanel?.orderOut(nil)
            return
        }

        panel.updatePlacement(screen: screen, position: state.keystrokePosition)
        panel.orderFrontRegardless()
    }

    // MARK: - Camera Overlay Lifecycle (Multi-Camera, Independent & Above Canvas)

    private func resolvedActiveCameraIDs() -> [String] {
        let connectedIDs = Set(cameraCaptureManager.availableDevices.map(\.id))
        let enabledConnected = state.enabledCameraIDs.filter { connectedIDs.contains($0) }
        if !enabledConnected.isEmpty {
            return enabledConnected
        }
        if let defaultID = cameraCaptureManager.defaultDeviceID {
            return [defaultID]
        }
        return []
    }

    private func syncCameraOverlay(promptIfNeeded: Bool) {
        guard state.showCameraOverlay else {
            stopCameraHoverMonitors()
            for panel in cameraOverlayPanels.values {
                panel.detachSession()
                panel.resetHoverState()
                panel.orderOut(nil)
                panel.close()
            }
            cameraOverlayPanels.removeAll()
            cameraCaptureManager.stopAll()
            return
        }

        cameraCaptureManager.refreshDevices()
        let activeIDs = resolvedActiveCameraIDs()
        let activeSet = Set(activeIDs)

        // If user enabled Camera Overlay with no explicit camera checked yet, auto-check the default camera
        // so Settings and Menu Bar immediately reflect it.
        if state.enabledCameraIDs.isEmpty, let firstID = activeIDs.first {
            state.setCameraEnabled(true, for: firstID)
            return
        }

        cameraCaptureManager.syncActiveCameras(desiredDeviceIDs: activeIDs, promptIfNeeded: promptIfNeeded)

        // Retire panels for cameras no longer active
        for (id, panel) in cameraOverlayPanels where !activeSet.contains(id) {
            panel.detachSession()
            panel.resetHoverState()
            panel.orderOut(nil)
            panel.close()
            cameraOverlayPanels.removeValue(forKey: id)
        }

        // Create or update one floating panel per active camera
        var newlyCreatedTuckIDs: Set<String> = []
        for cameraID in activeIDs {
            let profile = state.profile(for: cameraID)
            let liveSession = cameraCaptureManager.session(for: cameraID)
            let panel: CameraOverlayPanel
            if let existing = cameraOverlayPanels[cameraID] {
                existing.updateSession(liveSession)
                existing.apply(profile: profile)
                existing.orderFrontRegardless()
                panel = existing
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
                }
                created.onContextMenuAction = { [weak self] action in
                    self?.handleCameraContextMenuAction(action, for: cameraID)
                }
                created.onTuckStateChanged = { [weak self] _ in
                    self?.evaluateCameraHoverState()
                }
                cameraOverlayPanels[cameraID] = created
                created.orderFrontRegardless()
                panel = created
                if profile.startTucked {
                    newlyCreatedTuckIDs.insert(cameraID)
                }
            }

            panel.updateWindowLevel(
                hoverBehavior: profile.hoverBehavior,
                isOverlayVisible: state.isOverlayVisible,
                boardMode: state.boardMode,
                optionKeyHeld: NSEvent.modifierFlags.contains(.option)
            )
            cameraCaptureManager.setBackgroundMode(profile.backgroundMode, for: cameraID) { [weak panel] cgImage in
                DispatchQueue.main.async { [weak panel] in
                    panel?.updateSegmentedFrame(cgImage)
                }
            }
        }

        updateCameraPanelPlacement(for: nil, animated: false)
        for cameraID in newlyCreatedTuckIDs {
            guard let panel = cameraOverlayPanels[cameraID] else { continue }
            let profile = state.profile(for: cameraID)
            let screen = panel.screen ?? preferredEnabledScreen() ?? NSScreen.main ?? NSScreen.screens.first
            if let screen {
                let edge = profile.preferredTuckEdge(in: screen.visibleFrame)
                panel.tuck(to: edge, in: screen.visibleFrame, animated: false)
            }
        }
        syncCameraHoverMonitors()
        evaluateCameraHoverState()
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
                targetScreen = NSScreen.screens.first { NSMouseInRect(customCenter, $0.frame, false) }
                    ?? preferredEnabledScreen()
                    ?? NSScreen.main
                    ?? NSScreen.screens.first
            } else {
                targetScreen = preferredEnabledScreen()
                    ?? screenContainingCursor()
                    ?? NSScreen.main
                    ?? NSScreen.screens.first
            }

            guard let screen = targetScreen else { continue }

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
            pendingCameraHoverFlush?.cancel()
            pendingCameraHoverFlush = nil
        }

        if hasVisibleCameras {
            if cameraHoverFlagsMonitor == nil {
                cameraHoverFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            self?.evaluateCameraHoverState()
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            self?.evaluateCameraHoverState()
                        }
                    }
                }
            }
            if cameraHoverLocalFlagsMonitor == nil {
                cameraHoverLocalFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    self?.evaluateCameraHoverState()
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
        pendingCameraHoverFlush?.cancel()
        pendingCameraHoverFlush = nil
    }

    private func coalesceCameraHoverEvaluation() {
        let now = CACurrentMediaTime()
        let elapsed = now - lastCameraHoverEvalTime
        if elapsed >= Self.cameraHoverCoalesceInterval {
            pendingCameraHoverFlush?.cancel()
            pendingCameraHoverFlush = nil
            lastCameraHoverEvalTime = now
            evaluateCameraHoverState()
            return
        }

        guard pendingCameraHoverFlush == nil else { return }
        let delay = Self.cameraHoverCoalesceInterval - elapsed
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingCameraHoverFlush = nil
            self.lastCameraHoverEvalTime = CACurrentMediaTime()
            self.evaluateCameraHoverState()
        }
        pendingCameraHoverFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func evaluateCameraHoverState() {
        guard state.showCameraOverlay else { return }
        let cursor = NSEvent.mouseLocation
        let optionHeld = NSEvent.modifierFlags.contains(.option)

        for (cameraID, panel) in cameraOverlayPanels {
            let profile = state.profile(for: cameraID)
            panel.updateWindowLevel(
                hoverBehavior: profile.hoverBehavior,
                isOverlayVisible: state.isOverlayVisible,
                boardMode: state.boardMode,
                optionKeyHeld: optionHeld
            )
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
        guard let backdrop = boardBackdropPanels[displayID] else { return }
        if state.isOverlayVisible && state.boardMode != .transparent {
            backdrop.sync(boardMode: state.boardMode, pattern: state.boardPattern, panOffset: panOffset)
            backdrop.orderFrontRegardless()
        } else {
            backdrop.orderOut(nil)
        }
    }

    private func syncCameraWindowLevels(optionKeyHeld: Bool = NSEvent.modifierFlags.contains(.option)) {
        guard state.showCameraOverlay else { return }
        for (cameraID, panel) in cameraOverlayPanels {
            let profile = state.profile(for: cameraID)
            panel.updateWindowLevel(
                hoverBehavior: profile.hoverBehavior,
                isOverlayVisible: state.isOverlayVisible,
                boardMode: state.boardMode,
                optionKeyHeld: optionKeyHeld
            )
            panel.orderFrontRegardless()
        }
    }

    private func handleCameraContextMenuAction(_ action: CameraContextMenuAction, for cameraID: String) {
        switch action {
        case .cycleCorner:
            cameraOverlayPanels[cameraID]?.clearTuckState()
            state.cycleCameraPosition(for: cameraID)
        case .snapTo(let position):
            cameraOverlayPanels[cameraID]?.clearTuckState()
            state.snapCamera(cameraID, to: position)
        case .tuck(let edge):
            guard let panel = cameraOverlayPanels[cameraID] else { return }
            let screen = panel.screen ?? preferredEnabledScreen() ?? NSScreen.main ?? NSScreen.screens.first
            if let screen {
                panel.tuck(to: edge, in: screen.visibleFrame, animated: true)
            }
        case .untuck:
            cameraOverlayPanels[cameraID]?.untuck(animated: true)
        case .setEdgeStyle(let style):
            var profile = state.profile(for: cameraID)
            profile.edgeStyle = style
            state.setProfile(profile, for: cameraID)
        case .setBackgroundMode(let mode):
            var profile = state.profile(for: cameraID)
            profile.backgroundMode = mode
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

    private func syncToolbarVisibility() {
        guard state.isOverlayVisible && state.isToolbarVisible,
              let screen = preferredEnabledScreen() else {
            toolbarPanel?.orderOut(nil)
            return
        }

        ensureToolbarPanel()
        guard let toolbarPanel else { return }
        if !toolbarPanel.isVisible || !screen.frame.intersects(toolbarPanel.frame) {
            toolbarPanel.positionAtBottomCenter(of: screen)
        }
        toolbarPanel.orderFrontRegardless()
    }

    private func syncAllCanvases() {
        let cursorLocation = NSEvent.mouseLocation
        for (displayID, entry) in canvasPanels {
            syncBoardBackdropPanel(for: displayID, panOffset: entry.view.boardPanOffset)
            entry.panel.updateLevel(for: state.boardMode)
            entry.view.syncBoardMode()
            entry.view.syncToolAndFocusState(cursorScreenPoint: cursorLocation)
        }
        if state.isOverlayVisible && state.isToolbarVisible {
            toolbarPanel?.orderFrontRegardless()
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
    }

    // MARK: - Canvas Commands

    private func clearAllCanvases() {
        for entry in canvasPanels.values {
            entry.view.clearAll(recordUndo: true)
        }
        refreshHistoryState()
    }

    var hasBoardStrokes: Bool {
        canvasPanels.values.contains { $0.view.hasBoardStrokes }
    }

    func collectBoardStrokes() -> [CommittedStroke] {
        if let active = activeCanvasView(), active.hasBoardStrokes {
            return active.boardStrokes
        }
        return canvasPanels.values.flatMap { $0.view.boardStrokes }
    }

    func collectBoardFills() -> [CommittedFill] {
        if let active = activeCanvasView(), active.hasBoardStrokes {
            return active.boardFills
        }
        return canvasPanels.values.flatMap { $0.view.boardFills }
    }

    func captureBoardScene() {
        guard let canvas = activeCanvasView() else { return }
        if state.boardMode == .transparent {
            state.setBoardMode(state.preferredBoardStyle, ensureVisible: true)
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
        scheduleWhiteboardAutoSave()
    }

    func navigateToBoardScene(id: UUID) {
        guard let idx = state.boardScenes.firstIndex(where: { $0.id == id }) else { return }
        activeBoardSceneIndex = idx
        let scene = state.boardScenes[idx]
        if state.boardMode == .transparent {
            state.setBoardMode(state.preferredBoardStyle, ensureVisible: true)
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
        state.boardScenes.removeAll { $0.id == id }
        if activeBoardSceneIndex >= state.boardScenes.count {
            activeBoardSceneIndex = state.boardScenes.count - 1
        }
        scheduleWhiteboardAutoSave()
    }

    func clearWhiteboard(recordUndo: Bool = false, saveBeforeClearing: Bool = true) {
        if saveBeforeClearing {
            // Save the completed session into its existing .wb file before clearing,
            // then rotate so the next whiteboard session gets a fresh filename.
            flushWhiteboardAutoSave(rotateSession: true)
        }
        state.boardScenes.removeAll()
        for entry in canvasPanels.values {
            entry.view.clearBoard(recordUndo: recordUndo)
        }
        refreshHistoryState()
    }

    func scheduleWhiteboardAutoSave() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard state.whiteboardAutoSaveEnabled, (hasBoardStrokes || !state.boardScenes.isEmpty) else { return }

        pendingWhiteboardAutoSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flushWhiteboardAutoSave(rotateSession: false)
        }
        pendingWhiteboardAutoSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    @discardableResult
    func flushWhiteboardAutoSave(rotateSession: Bool = false) -> URL? {
        pendingWhiteboardAutoSave?.cancel()
        pendingWhiteboardAutoSave = nil

        guard state.whiteboardAutoSaveEnabled else {
            if rotateSession { currentWhiteboardSessionFileName = nil }
            return nil
        }

        let strokes = collectBoardStrokes()
        let fills = collectBoardFills()
        let scenes = state.boardScenes
        guard !strokes.isEmpty || !fills.isEmpty || !scenes.isEmpty else {
            if rotateSession { currentWhiteboardSessionFileName = nil }
            return nil
        }

        let fileName = currentWhiteboardSessionFileName ?? WhiteboardWBExporter.defaultFileName()
        currentWhiteboardSessionFileName = fileName

        let fileURL = state.resolvedWhiteboardSaveDirectoryURL.appendingPathComponent(fileName)
        let ok = WhiteboardWBExporter.writeWBFile(strokes: strokes, fills: fills, scenes: scenes, to: fileURL)

        if rotateSession {
            currentWhiteboardSessionFileName = nil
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
        if let target = activeCanvasView(), target.canUndo {
            target.undo()
        } else if let anyUndoable = canvasPanels.values.first(where: { $0.view.canUndo })?.view {
            anyUndoable.undo()
        }
        refreshHistoryState()
    }

    private func redoActiveCanvas() {
        if let target = activeCanvasView(), target.canRedo {
            target.redo()
        } else if let anyRedoable = canvasPanels.values.first(where: { $0.view.canRedo })?.view {
            anyRedoable.redo()
        }
        refreshHistoryState()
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

    private func refreshHistoryState() {
        state.hasStrokes = canvasPanels.values.contains { $0.view.hasStrokes }
        state.hasBoardStrokes = canvasPanels.values.contains { $0.view.hasBoardStrokes }
        state.canUndo = canvasPanels.values.contains { $0.view.canUndo }
        state.canRedo = canvasPanels.values.contains { $0.view.canRedo }
        if state.hasBoardStrokes {
            scheduleWhiteboardAutoSave()
        }
    }

    // MARK: - Keyboard Shortcuts on Active Overlay

    private func handleCanvasKeyEvent(_ event: NSEvent, on displayID: CGDirectDisplayID) -> Bool {
        lastActiveDisplayID = displayID
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if state.shortcut(for: .openSettings).matches(event: event) {
            state.onOpenSettings?()
            return true
        }
        if state.shortcut(for: .quit).matches(event: event) {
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
            guard state.boardMode == .transparent else { return true }
            DiagnosticLogger.shared.log("overlay", "keyShortcut", details: "action=focus keyCode=\(event.keyCode) display=\(displayID)")
            state.toggleFocus()
            return true
        }
        if state.shortcut(for: .toggleBoard).matches(event: event) {
            state.toggleBoardMode()
            return true
        }
        if state.shortcut(for: .cycleBoardPattern).matches(event: event) {
            if state.boardMode != .transparent {
                state.cycleBoardPattern()
                return true
            }
        }
        if state.shortcut(for: .captureScene).matches(event: event) {
            captureBoardScene()
            return true
        }
        if state.shortcut(for: .toggleToolbar).matches(event: event) {
            state.toggleToolbar()
            return true
        }
        if state.shortcut(for: .clearCanvas).matches(event: event) {
            clearAllCanvases()
            return true
        }
        if state.shortcut(for: .toggleCamera).matches(event: event) {
            state.toggleCameraOverlay()
            return true
        }
        if state.shortcut(for: .cycleCameraPosition).matches(event: event) {
            state.cycleAllCameraPositions()
            return true
        }
        if state.shortcut(for: .toggleRecording).matches(event: event) {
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
            if let active = activeCanvasView(), active.deleteSelectedStrokes() {
                refreshHistoryState()
                return true
            }
            clearAllCanvases()
            return true
        }

        if event.keyCode == UInt16(kVK_Tab) && flags.isEmpty {
            state.toggleToolbar()
            return true
        }

        if event.keyCode == UInt16(kVK_ANSI_Equal) || event.keyCode == UInt16(kVK_ANSI_KeypadPlus) {
            state.increasePenWidth()
            return true
        }
        if event.keyCode == UInt16(kVK_ANSI_Minus) || event.keyCode == UInt16(kVK_ANSI_KeypadMinus) {
            state.decreasePenWidth()
            return true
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
