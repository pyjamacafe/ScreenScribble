import AppKit
import Carbon.HIToolbox
import Observation

/// Native AppKit `NSStatusItem` + `NSMenu` controller so every menu option, toggle, and submenu
/// renders crisp macOS SF Symbol icons (`NSMenuItem.image`), works with zero idle CPU, and never
/// collapses open submenus while screen recording is active.
@MainActor
final class StatusBarMenuController: NSObject, NSMenuDelegate {
    private unowned let controller: AppController
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var menuActions: [@MainActor () -> Void] = []
    private var isObservingIcon = false
    private var lastStatusIconKey: String?

    private static var symbolImageCache: [String: NSImage] = [:]
    private static var colorSwatchCache: [String: NSImage] = [:]
    private static var colorSwatchCacheOrder: [String] = []
    private static let maxColorSwatchCacheEntries = 128

    init(controller: AppController) {
        self.controller = controller
        super.init()

        // Never attach to the system menu bar during automated XCTest host runs.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        self.statusItem = item

        updateStatusIcon()
        startObservingStatusIcon()
    }

    isolated deinit {
        menuActions.removeAll()
        menu.delegate = nil
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    // MARK: - Live Status Bar Icon Observation

    private func startObservingStatusIcon() {
        guard !isObservingIcon else { return }
        isObservingIcon = true
        observeNextStatusIconChange()
    }

    private func observeNextStatusIconChange() {
        withObservationTracking {
            _ = controller.recordingManager.isRecording
            _ = controller.keyboardCleaningManager.isActive
            _ = controller.state.menuBarSymbolName
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateStatusIcon()
                self.observeNextStatusIconChange()
            }
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let isRecording = controller.recordingManager.isRecording
        let isKeyboardCleaning = controller.keyboardCleaningManager.isActive
        let symbolName = controller.state.menuBarSymbolName
        let iconKey: String
        if isRecording {
            iconKey = "recording"
        } else if isKeyboardCleaning {
            iconKey = "keyboardCleaning"
        } else {
            iconKey = "idle:\(symbolName)"
        }
        guard iconKey != lastStatusIconKey else { return }
        lastStatusIconKey = iconKey

        if isRecording {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            if let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")?
                .withSymbolConfiguration(config) {
                img.isTemplate = false
                button.image = img
            }
        } else if isKeyboardCleaning {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            if let img = NSImage(systemSymbolName: "keyboard.fill", accessibilityDescription: "Keyboard Cleaning Mode Active")?
                .withSymbolConfiguration(config) {
                img.isTemplate = false
                button.image = img
            }
        } else {
            if let img = Self.statusBarIdleSymbolImage(named: symbolName) {
                button.image = img
            }
        }
        button.title = ""
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        controller.updateManager.checkIfStale()
    }

    static let relevantMenuUpdateProperties: NSMenu.Properties = [
        .propertyItemTitle,
        .propertyItemImage,
        .propertyItemKeyEquivalent,
        .propertyItemEnabled
    ]

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        let props = menu.propertiesToUpdate
        if !props.isEmpty && props.isDisjoint(with: Self.relevantMenuUpdateProperties) && !menu.items.isEmpty {
            return
        }
        controller.state.refreshConnectedDisplays()
        controller.keyboardCleaningManager.refreshPermissionStatus()
        rebuildMenu(menu)
    }

    // MARK: - Menu Construction

    /// Builds the full menu tree (exposed internally so unit tests can verify icons & structure).
    func rebuildMenu(_ root: NSMenu) {
        root.removeAllItems()
        menuActions.removeAll()

        let state = controller.state
        let recManager = controller.recordingManager
        let cameraManager = controller.windowManager.cameraCaptureManager
        let vdManager = controller.virtualDisplayManager
        let cleaningManager = controller.keyboardCleaningManager
        let toolsEnabled = state.isAppEnabled

        // 1. Master power switch
        root.addItem(makeItem(
            title: toolsEnabled ? "Deactivate Tools" : "Activate Tools",
            symbol: toolsEnabled ? "power.circle.fill" : "power.circle",
            shortcut: state.shortcut(for: .toggleAppEnabled),
            action: { [weak controller] in
                guard let controller else { return }
                controller.setAppEnabled(!controller.state.isAppEnabled)
            }
        ))

        root.addItem(.separator())

        // 2. Quick toggles
        root.addItem(makeItem(
            title: state.isOverlayVisible ? "Hide Annotations" : "Start Annotating",
            symbol: state.isOverlayVisible ? "eye.slash" : "pencil.and.outline",
            shortcut: state.shortcut(for: .toggleOverlay),
            isEnabled: toolsEnabled,
            action: { [state] in state.toggleOverlay() }
        ))

        root.addItem(makeItem(
            title: "Show Keystrokes",
            symbol: "command.square",
            shortcut: state.shortcut(for: .toggleKeystrokes),
            isOn: state.showKeystrokes,
            isEnabled: toolsEnabled,
            action: { [state] in state.showKeystrokes.toggle() }
        ))

        root.addItem(makeItem(
            title: "Show Camera Overlay",
            symbol: CameraDeviceInfo.featureSymbolName,
            shortcut: state.shortcut(for: .toggleCamera),
            isOn: state.showCameraOverlay,
            isEnabled: toolsEnabled,
            action: { [state] in state.showCameraOverlay.toggle() }
        ))

        root.addItem(makeItem(
            title: recordingButtonTitle(manager: recManager),
            symbol: recManager.isRecording ? "stop.circle.fill" : "record.circle",
            shortcut: state.shortcut(for: .toggleRecording),
            isEnabled: toolsEnabled && !recManager.isBusy,
            action: { [weak controller] in
                guard let controller else { return }
                controller.toggleRecording()
            }
        ))

        root.addItem(.separator())

        // 3. Tool submenus
        root.addItem(buildAnnotationsSubmenu(state: state, isEnabled: toolsEnabled))
        root.addItem(buildRecordingSubmenu(state: state, recManager: recManager, isEnabled: toolsEnabled))
        root.addItem(buildCamerasSubmenu(state: state, cameraManager: cameraManager, isEnabled: toolsEnabled))
        root.addItem(buildVirtualScreenSubmenu(state: state, vdManager: vdManager, isEnabled: toolsEnabled))

        root.addItem(.separator())

        // 3b. Independent Utilities (always available even when Tools are deactivated)
        root.addItem(buildUtilitiesSubmenu(cleaningManager: cleaningManager))

        root.addItem(.separator())

        // 4. Diagnostics & feedback
        root.addItem(makeItem(
            title: "Debug Mode",
            symbol: "ladybug",
            isOn: state.diagnosticLoggingEnabled,
            action: { [state] in state.diagnosticLoggingEnabled.toggle() }
        ))

        if state.diagnosticLoggingEnabled {
            root.addItem(makeItem(
                title: "Reveal Debug Log…",
                symbol: "doc.text.magnifyingglass",
                action: {
                    Task {
                        await DiagnosticLogger.shared.revealLogInFinderAsync()
                    }
                }
            ))
        }

        root.addItem(makeItem(
            title: "Report an Issue…",
            symbol: "exclamationmark.bubble",
            action: { DiagnosticLogger.openNewGitHubIssue() }
        ))

        root.addItem(.separator())

        // 5. App controls
        root.addItem(makeItem(
            title: controller.updateManager.menuItemTitle,
            symbol: controller.updateManager.availableRelease != nil ? "arrow.down.circle.fill" : "arrow.triangle.2.circlepath",
            isEnabled: !controller.updateManager.isBusy,
            action: { [weak controller] in
                guard let controller else { return }
                controller.updaterWindowController.present(updateManager: controller.updateManager)
                Task { @MainActor [weak controller] in
                    await controller?.recordingManager.refreshContentFilterIfRecording()
                }
                if let release = controller.updateManager.availableRelease {
                    Task { [weak controller] in
                        await controller?.updateManager.installAndRelaunch(release)
                    }
                } else if case .readyToInstallDMG(_, let fileURL, _) = controller.updateManager.status {
                    controller.updateManager.openDownloadedInstaller(fileURL)
                } else {
                    Task { [weak controller] in
                        await controller?.updateManager.checkForUpdates(userInitiated: true)
                    }
                }
            }
        ))

        root.addItem(makeItem(
            title: "Settings…",
            symbol: "gearshape",
            shortcut: state.shortcut(for: .openSettings),
            action: { [weak controller] in
                guard let controller else { return }
                controller.openSettingsWindow()
            }
        ))

        root.addItem(makeItem(
            title: "Restart DemoRig",
            symbol: "arrow.clockwise",
            action: { [weak controller] in
                guard let controller else { return }
                controller.restartApplication()
            }
        ))

        root.addItem(makeItem(
            title: "Quit DemoRig",
            symbol: "power",
            shortcut: state.shortcut(for: .quit),
            action: { [weak controller] in
                guard let controller else { return }
                controller.quitApplication()
            }
        ))
    }

    // MARK: - Submenu Builders

    private func buildAnnotationsSubmenu(state: SessionState, isEnabled: Bool) -> NSMenuItem {
        let title = state.isOverlayVisible ? "Annotations (\(state.activeTool.title))" : "Annotations"
        return makeSubmenuItem(title: title, symbol: "paintbrush.pointed", isEnabled: isEnabled) { submenu in
            submenu.addItem(makeItem(
                title: state.isOverlayVisible ? "Hide Annotations" : "Start Annotating",
                symbol: state.isOverlayVisible ? "eye.slash" : "pencil.and.outline",
                shortcut: state.shortcut(for: .toggleOverlay),
                action: { [state] in state.toggleOverlay() }
            ))

            submenu.addItem(.separator())

            // Tool picker
            submenu.addItem(makeSubmenuItem(title: "Tool: \(state.activeTool.title)", symbol: state.activeTool.symbolName) { toolMenu in
                for tool in AnnotationTool.allCases where !(state.boardMode != .transparent && tool == .focus) {
                    toolMenu.addItem(makeItem(
                        title: tool.title,
                        symbol: tool.symbolName,
                        shortcut: state.shortcut(for: ShortcutAction.action(for: tool)),
                        isOn: state.activeTool == tool,
                        action: { [state] in
                            if tool == .focus {
                                state.toggleFocus(ensureVisible: true)
                            } else {
                                state.selectTool(tool, ensureVisible: true)
                            }
                        }
                    ))
                }
            })

            // Pen / Board Color picker with colored dot icons
            let colorTitle = state.boardMode == .transparent
                ? "Pen Color: \(state.penColor.title)"
                : "Board Pen Color: \(state.activeBoardPenColor.name)"
            submenu.addItem(makeSubmenuItem(title: colorTitle, symbol: "paintpalette") { colorMenu in
                if state.boardMode == .transparent {
                    for (index, color) in PenColor.allCases.enumerated() {
                        let item = makeItem(
                            title: color.title,
                            customImage: Self.colorSwatchImage(color.nsColor),
                            keyEquivalent: "\(index + 1)",
                            keyModifiers: [],
                            isOn: state.penColor == color,
                            action: { [state] in state.penColor = color }
                        )
                        colorMenu.addItem(item)
                    }
                } else {
                    for (index, color) in state.boardPalette.enumerated() {
                        let item = makeItem(
                            title: color.name,
                            customImage: Self.colorSwatchImage(color.nsColor),
                            keyEquivalent: "\(index + 1)",
                            keyModifiers: [],
                            isOn: state.selectedBoardPaletteIndex == index,
                            action: { [state] in state.selectedBoardPaletteIndex = index }
                        )
                        colorMenu.addItem(item)
                    }
                }
            })

            // Pen Width
            submenu.addItem(makeSubmenuItem(
                title: "Pen Width: \(state.penWidth.title) (\(state.penWidth.displayPoints))",
                symbol: "scribble.variable"
            ) { widthMenu in
                for width in PenWidth.allCases {
                    widthMenu.addItem(makeItem(
                        title: "\(width.title) (\(width.displayPoints))",
                        symbol: "line.diagonal",
                        isOn: state.penWidth == width,
                        action: { [state] in state.penWidth = width }
                    ))
                }
                widthMenu.addItem(.separator())
                widthMenu.addItem(makeItem(
                    title: "Increase Width",
                    symbol: "plus",
                    keyEquivalent: "+",
                    keyModifiers: [],
                    isEnabled: state.penWidth != .thick,
                    action: { [state] in state.increasePenWidth() }
                ))
                widthMenu.addItem(makeItem(
                    title: "Decrease Width",
                    symbol: "minus",
                    keyEquivalent: "-",
                    keyModifiers: [],
                    isEnabled: state.penWidth != .thin,
                    action: { [state] in state.decreasePenWidth() }
                ))
            })

            // Board / Whiteboard submenu
            state.refreshSystemAppearance(applyIfBoardActive: false)
            let systemAppearanceLabel = state.isSystemDarkMode ? "Dark" : "Light"
            let boardSubmenuTitle: String = (state.boardMode != .transparent && state.boardThemePreference == .system)
                ? "Board: System (\(systemAppearanceLabel))"
                : "Board: \(state.boardMode.title)"
            submenu.addItem(makeSubmenuItem(title: boardSubmenuTitle, symbol: "rectangle.on.rectangle") { boardMenu in
                let enableBoardTitle: String = (state.boardThemePreference == .system)
                    ? "Enable Board (System · \(systemAppearanceLabel))"
                    : "Enable \(state.preferredBoardStyle.title)"
                boardMenu.addItem(makeItem(
                    title: state.boardMode == .transparent ? enableBoardTitle : "Hide Board (Transparent)",
                    symbol: state.boardMode == .transparent ? "rectangle.fill" : "rectangle.dashed",
                    shortcut: state.shortcut(for: .toggleBoard),
                    action: { [state] in
                        if !state.isOverlayVisible {
                            state.refreshSystemAppearance(applyIfBoardActive: false)
                            state.setBoardMode(state.preferredBoardStyle, ensureVisible: true, updatePreference: false)
                        } else {
                            state.toggleBoardMode()
                        }
                    }
                ))

                boardMenu.addItem(.separator())

                boardMenu.addItem(makeItem(
                    title: BoardMode.transparent.title,
                    symbol: BoardMode.transparent.symbolName,
                    isOn: state.boardMode == .transparent,
                    action: { [state] in state.setBoardMode(.transparent, ensureVisible: true, updatePreference: false) }
                ))
                boardMenu.addItem(makeItem(
                    title: "Match System (\(systemAppearanceLabel))",
                    symbol: BoardThemePreference.system.symbolName,
                    isOn: state.boardMode != .transparent && state.boardThemePreference == .system,
                    action: { [state] in state.setBoardThemePreference(.system, activateBoard: true, ensureVisible: true) }
                ))
                boardMenu.addItem(makeItem(
                    title: BoardMode.whiteboard.title,
                    symbol: BoardMode.whiteboard.symbolName,
                    isOn: state.boardMode == .whiteboard && state.boardThemePreference == .light,
                    action: { [state] in state.setBoardMode(.whiteboard, ensureVisible: true, updatePreference: true) }
                ))
                boardMenu.addItem(makeItem(
                    title: BoardMode.blackboard.title,
                    symbol: BoardMode.blackboard.symbolName,
                    isOn: state.boardMode == .blackboard && state.boardThemePreference == .dark,
                    action: { [state] in state.setBoardMode(.blackboard, ensureVisible: true, updatePreference: true) }
                ))

                boardMenu.addItem(makeItem(
                    title: "Warm Paper (Light Board)",
                    symbol: "cup.and.saucer",
                    isOn: state.boardWarmPaper,
                    action: { [state] in state.boardWarmPaper.toggle() }
                ))

                boardMenu.addItem(.separator())

                boardMenu.addItem(makeSubmenuItem(
                    title: "Background Pattern: \(state.boardPattern.title)",
                    symbol: state.boardPattern.symbolName
                ) { patternMenu in
                    patternMenu.addItem(makeItem(
                        title: "Cycle Pattern",
                        symbol: "arrow.triangle.2.circlepath",
                        shortcut: state.shortcut(for: .cycleBoardPattern),
                        isEnabled: state.boardMode != .transparent,
                        action: { [state] in state.cycleBoardPattern() }
                    ))
                    patternMenu.addItem(.separator())
                    for pattern in BoardPattern.allCases {
                        patternMenu.addItem(makeItem(
                            title: pattern.title,
                            symbol: pattern.symbolName,
                            isOn: state.boardPattern == pattern,
                            action: { [state] in state.boardPattern = pattern }
                        ))
                    }
                })

                boardMenu.addItem(.separator())

                boardMenu.addItem(makeItem(
                    title: "Capture Scene",
                    symbol: "camera.viewfinder",
                    shortcut: state.shortcut(for: .captureScene),
                    isEnabled: state.boardMode != .transparent,
                    action: { [state] in state.captureBoardScene() }
                ))

                if !state.boardScenes.isEmpty {
                    boardMenu.addItem(makeSubmenuItem(title: "Scenes (\(state.boardScenes.count))", symbol: "rectangle.stack") { scenesMenu in
                        for scene in state.boardScenes {
                            scenesMenu.addItem(makeItem(
                                title: scene.name,
                                symbol: "photo",
                                action: { [state] in state.navigateToBoardScene(id: scene.id) }
                            ))
                        }
                        scenesMenu.addItem(.separator())
                        scenesMenu.addItem(makeSubmenuItem(title: "Delete Scene", symbol: "trash") { deleteMenu in
                            for scene in state.boardScenes {
                                deleteMenu.addItem(makeItem(
                                    title: scene.name,
                                    symbol: "trash",
                                    action: { [state] in state.deleteBoardScene(id: scene.id) }
                                ))
                            }
                        })
                    })
                }

                boardMenu.addItem(.separator())

                boardMenu.addItem(makeItem(
                    title: "Save Whiteboard As (.wb)…",
                    symbol: "square.and.arrow.down",
                    isEnabled: state.hasBoardStrokes,
                    action: { [state] in state.saveWhiteboardAsPDF() }
                ))

                boardMenu.addItem(makeItem(
                    title: "Open Whiteboards Folder…",
                    symbol: "folder",
                    action: { [weak controller] in
                        guard let controller else { return }
                        controller.openWhiteboardsFolder()
                    }
                ))

                boardMenu.addItem(makeItem(
                    title: "Clear Whiteboard",
                    symbol: "trash",
                    isEnabled: state.hasBoardStrokes,
                    action: { [state] in state.clearWhiteboard() }
                ))
            })

            submenu.addItem(.separator())

            submenu.addItem(makeItem(
                title: "Show Floating Toolbar",
                symbol: "dock.rectangle",
                shortcut: state.shortcut(for: .toggleToolbar),
                isOn: state.isToolbarVisible,
                action: { [state] in state.setToolbarVisible(!state.isToolbarVisible) }
            ))

            submenu.addItem(makeSubmenuItem(
                title: "Displays (\(state.enabledDisplayCount)/\(state.connectedDisplays.count))",
                symbol: "display.2"
            ) { displaysMenu in
                for display in state.connectedDisplays {
                    displaysMenu.addItem(makeItem(
                        title: display.name,
                        symbol: "display",
                        isOn: state.isDisplayEnabled(display.id),
                        action: { [state] in
                            state.setDisplayEnabled(!state.isDisplayEnabled(display.id), for: display.id)
                        }
                    ))
                }
                if !state.excludedDisplayIDs.isEmpty {
                    displaysMenu.addItem(.separator())
                    displaysMenu.addItem(makeItem(
                        title: "Enable All Displays",
                        symbol: "checkmark.circle",
                        action: { [state] in state.enableAllDisplays() }
                    ))
                }
            })

            submenu.addItem(makeItem(
                title: "Clear Canvas",
                symbol: "trash",
                shortcut: state.shortcut(for: .clearCanvas),
                isEnabled: state.hasStrokes,
                action: { [state] in state.clearCanvas() }
            ))

            submenu.addItem(.separator())

            submenu.addItem(makeItem(
                title: "Sharpie: Persistent Strokes",
                symbol: "highlighter",
                isOn: state.sharpiePersistent,
                action: { [state] in state.sharpiePersistent.toggle() }
            ))

            submenu.addItem(makeItem(
                title: "Auto-Clear on Hide",
                symbol: "eraser",
                isOn: state.autoClearOnHide,
                action: { [state] in state.autoClearOnHide.toggle() }
            ))

            submenu.addItem(makeItem(
                title: "Apple Pencil / Stylus Only",
                symbol: "applepencil.and.scribble",
                isOn: state.pencilOnlyMode,
                action: { [state] in state.pencilOnlyMode.toggle() }
            ))
        }
    }

    private func buildRecordingSubmenu(
        state: SessionState,
        recManager: ScreenRecordingManager,
        isEnabled: Bool
    ) -> NSMenuItem {
        let title = recManager.isRecording ? "Screen Recording (Active)" : "Screen Recording"
        let locked = recManager.isRecording || recManager.isBusy
        return makeSubmenuItem(
            title: title,
            symbol: recManager.isRecording ? "record.circle.fill" : "record.circle",
            isEnabled: isEnabled
        ) { submenu in
            submenu.addItem(makeItem(
                title: recordingButtonTitle(manager: recManager),
                symbol: recManager.isRecording ? "stop.circle.fill" : "record.circle",
                shortcut: state.shortcut(for: .toggleRecording),
                isEnabled: !recManager.isBusy,
                action: { [weak controller] in
                    guard let controller else { return }
                    controller.toggleRecording()
                }
            ))

            if recManager.isRecording {
                if let display = recManager.activeDisplayName, let res = recManager.activeResolutionLabel {
                    submenu.addItem(makeInfoItem(title: "\(display) · \(res)", symbol: "info.circle"))
                }
            } else if let error = recManager.lastError {
                submenu.addItem(makeInfoItem(title: error, symbol: "exclamationmark.triangle"))
            }

            submenu.addItem(.separator())

            submenu.addItem(makeSubmenuItem(
                title: "Target Display: \(recordingTargetDisplayLabel(state: state))",
                symbol: "display",
                isEnabled: !locked
            ) { targetMenu in
                targetMenu.addItem(makeItem(
                    title: "Auto (Virtual Screen / Active Display)",
                    symbol: "sparkles",
                    isOn: state.recordingTargetDisplayID.isEmpty,
                    action: { [state] in state.recordingTargetDisplayID = "" }
                ))
                if !state.connectedDisplays.isEmpty {
                    targetMenu.addItem(.separator())
                    for display in state.connectedDisplays {
                        targetMenu.addItem(makeItem(
                            title: "\(display.name) (\(display.width) × \(display.height))",
                            symbol: "display",
                            isOn: state.recordingTargetDisplayID == display.id,
                            action: { [state] in state.recordingTargetDisplayID = display.id }
                        ))
                    }
                }
            })

            submenu.addItem(makeSubmenuItem(
                title: "Resolution: \(state.recordingResolutionScale.shortTitle)",
                symbol: "sparkles.tv",
                isEnabled: !locked
            ) { resMenu in
                for scale in RecordingResolutionScale.allCases {
                    resMenu.addItem(makeItem(
                        title: scale.title,
                        symbol: "sparkles.tv",
                        isOn: state.recordingResolutionScale == scale,
                        action: { [state] in state.recordingResolutionScale = scale }
                    ))
                }
            })

            submenu.addItem(makeSubmenuItem(
                title: "Color: \(state.recordingColorProfile.shortTitle)",
                symbol: "paintpalette",
                isEnabled: !locked
            ) { colorMenu in
                for profile in RecordingColorProfile.allCases {
                    colorMenu.addItem(makeItem(
                        title: profile.title,
                        symbol: "paintpalette",
                        isOn: state.recordingColorProfile == profile,
                        action: { [state] in state.recordingColorProfile = profile }
                    ))
                }
            })

            submenu.addItem(makeSubmenuItem(
                title: "Quality: \(state.recordingQuality.shortTitle)",
                symbol: "dial.high",
                isEnabled: !locked
            ) { qualityMenu in
                for quality in RecordingQuality.allCases {
                    qualityMenu.addItem(makeItem(
                        title: quality.title,
                        symbol: "dial.high",
                        isOn: state.recordingQuality == quality,
                        action: { [state] in state.recordingQuality = quality }
                    ))
                }
            })

            submenu.addItem(makeItem(
                title: "Auto 720p HiDPI (2K) Virtual Screen",
                symbol: "aspectratio",
                isOn: state.recordingAutoEnable720pHiDPI,
                isEnabled: !locked,
                action: { [state] in state.recordingAutoEnable720pHiDPI.toggle() }
            ))

            submenu.addItem(.separator())

            submenu.addItem(makeItem(
                title: "System Audio",
                symbol: "speaker.wave.2",
                isOn: state.recordSystemAudio,
                isEnabled: !locked,
                action: { [state] in state.recordSystemAudio.toggle() }
            ))

            submenu.addItem(makeItem(
                title: "Microphone",
                symbol: "mic",
                isOn: state.recordMicrophone,
                isEnabled: !locked,
                action: { [state] in state.recordMicrophone.toggle() }
            ))

            submenu.addItem(makeItem(
                title: "Voice Isolation",
                symbol: "person.wave.2",
                isOn: state.recordingMicrophoneVoiceIsolation,
                isEnabled: !locked && state.recordMicrophone,
                action: { [state] in state.recordingMicrophoneVoiceIsolation.toggle() }
            ))

            submenu.addItem(makeItem(
                title: "Hide Toolbar in Recording",
                symbol: "dock.rectangle",
                isOn: state.recordingHideToolbar,
                isEnabled: !locked,
                action: { [state] in state.recordingHideToolbar.toggle() }
            ))

            submenu.addItem(.separator())

            if recManager.lastRecordingURL != nil {
                submenu.addItem(makeItem(
                    title: "Reveal Last Recording…",
                    symbol: "film",
                    action: { [recManager] in recManager.revealLastRecording() }
                ))
            }

            submenu.addItem(makeItem(
                title: "Open Recordings Folder…",
                symbol: "folder",
                action: { [weak controller] in
                    guard let controller else { return }
                    controller.openRecordingsFolder()
                }
            ))
        }
    }

    private func buildCamerasSubmenu(
        state: SessionState,
        cameraManager: CameraCaptureManager,
        isEnabled: Bool
    ) -> NSMenuItem {
        let selectedIDs = state.selectedCameraIDs
        let deviceByID = Dictionary(uniqueKeysWithValues: cameraManager.availableDevices.map { ($0.id, $0) })
        let selectedConnected = selectedIDs.compactMap { deviceByID[$0] }
        let enabledConnectedCount = selectedConnected.filter { state.isCameraEnabled($0.id) }.count
        let title = !selectedConnected.isEmpty ? "Cameras (\(enabledConnectedCount)/\(selectedConnected.count))" : "Cameras"

        return makeSubmenuItem(title: title, symbol: CameraDeviceInfo.featureSymbolName, isEnabled: isEnabled) { submenu in
            if selectedIDs.isEmpty {
                submenu.addItem(makeInfoItem(title: "No Cameras Selected", symbol: CameraDeviceInfo.emptySelectionSymbolName))
                submenu.addItem(.separator())
                submenu.addItem(makeItem(
                    title: "Select Cameras in Settings…",
                    symbol: "gearshape",
                    action: { [weak controller] in
                        controller?.openSettingsWindow(tab: .camera)
                    }
                ))
                return
            }

            for cameraID in selectedIDs {
                if let device = deviceByID[cameraID] {
                    let deviceEnabled = state.isCameraEnabled(device.id)
                    submenu.addItem(makeItem(
                        title: device.name,
                        symbol: device.symbolName,
                        isOn: deviceEnabled,
                        action: { [state] in
                            let newValue = !state.isCameraEnabled(device.id)
                            state.setCameraEnabled(newValue, for: device.id)
                            if newValue && !state.showCameraOverlay {
                                state.showCameraOverlay = true
                            }
                        }
                    ))
                } else {
                    let offlineName = state.displayName(forCameraID: cameraID, connectedDevices: cameraManager.availableDevices)
                    submenu.addItem(makeInfoItem(
                        title: "\(offlineName) (Disconnected)",
                        symbol: CameraDeviceInfo.symbolName(forName: offlineName, isExternal: false)
                    ))
                }
            }

            if !selectedConnected.isEmpty {
                submenu.addItem(.separator())

                for device in selectedConnected {
                    let deviceProfile = state.profile(for: device.id)
                    submenu.addItem(makeSubmenuItem(title: device.name, symbol: "slider.horizontal.3") { camMenu in
                        camMenu.addItem(makeItem(
                            title: "Cycle Corner",
                            symbol: "pip.swap",
                            action: { [state] in state.cycleCameraPosition(for: device.id) }
                        ))

                        let posTitle = "Smart Position: \(deviceProfile.customOrigin == nil ? deviceProfile.position.title : "Custom")"
                        camMenu.addItem(makeSubmenuItem(title: posTitle, symbol: "rectangle.inset.bottomright.filled") { posMenu in
                            for pos in CameraSmartPosition.allCases {
                                posMenu.addItem(makeItem(
                                    title: pos.title,
                                    symbol: "rectangle.inset.filled",
                                    isOn: deviceProfile.customOrigin == nil && deviceProfile.position == pos,
                                    action: { [state] in state.snapCamera(device.id, to: pos) }
                                ))
                            }
                        })

                        let currentLayer = deviceProfile.layerIndex
                        let lowerLayerBound = CameraDeviceProfile.layerIndexRange.lowerBound
                        let upperLayerBound = CameraDeviceProfile.layerIndexRange.upperBound
                        camMenu.addItem(makeSubmenuItem(title: "Layer Order: #\(currentLayer)", symbol: "square.3.layers.3d.top.filled") { layerMenu in
                            let canBringForward = currentLayer > lowerLayerBound
                            layerMenu.addItem(makeItem(
                                title: canBringForward ? "Bring Forward (#\(currentLayer - 1))" : "Bring Forward",
                                symbol: "square.2.layers.3d.top.filled",
                                isEnabled: canBringForward,
                                action: { [state] in
                                    var updated = state.profile(for: device.id)
                                    updated.layerIndex = max(lowerLayerBound, updated.layerIndex - 1)
                                    state.setProfile(updated, for: device.id)
                                }
                            ))
                            let canSendBackward = currentLayer < upperLayerBound
                            layerMenu.addItem(makeItem(
                                title: canSendBackward ? "Send Backward (#\(currentLayer + 1))" : "Send Backward",
                                symbol: "square.2.layers.3d.bottom.filled",
                                isEnabled: canSendBackward,
                                action: { [state] in
                                    var updated = state.profile(for: device.id)
                                    updated.layerIndex = min(upperLayerBound, updated.layerIndex + 1)
                                    state.setProfile(updated, for: device.id)
                                }
                            ))
                            layerMenu.addItem(.separator())
                            for index in 0...5 {
                                layerMenu.addItem(makeItem(
                                    title: index == 0 ? "#0 (Top)" : "#\(index)",
                                    symbol: "number",
                                    isOn: currentLayer == index,
                                    action: { [state] in
                                        var updated = state.profile(for: device.id)
                                        updated.layerIndex = index
                                        state.setProfile(updated, for: device.id)
                                    }
                                ))
                            }
                        })

                        camMenu.addItem(makeSubmenuItem(title: "Edge Style: \(deviceProfile.edgeStyle.title)", symbol: "square.on.square") { styleMenu in
                            for style in CameraEdgeStyle.allCases {
                                styleMenu.addItem(makeItem(
                                    title: style.title,
                                    symbol: "square.on.square",
                                    isOn: deviceProfile.edgeStyle == style,
                                    action: { [state] in
                                        var updated = state.profile(for: device.id)
                                        updated.edgeStyle = style
                                        state.setProfile(updated, for: device.id)
                                    }
                                ))
                            }
                        })

                        camMenu.addItem(makeSubmenuItem(title: "Aspect Ratio: \(deviceProfile.aspectRatio.title)", symbol: "aspectratio") { ratioMenu in
                            for ratio in CameraAspectRatio.allCases {
                                ratioMenu.addItem(makeItem(
                                    title: ratio.title,
                                    symbol: "aspectratio",
                                    isOn: deviceProfile.aspectRatio == ratio,
                                    action: { [state] in
                                        var updated = state.profile(for: device.id)
                                        updated.aspectRatio = ratio
                                        state.setProfile(updated, for: device.id)
                                    }
                                ))
                            }
                        })

                        camMenu.addItem(makeItem(
                            title: "Mirror Horizontally",
                            symbol: "arrow.left.and.right",
                            isOn: deviceProfile.isMirrored,
                            action: { [state] in
                                var updated = state.profile(for: device.id)
                                updated.isMirrored.toggle()
                                state.setProfile(updated, for: device.id)
                            }
                        ))

                        camMenu.addItem(makeItem(
                            title: "Option + Double-Click for Full Screen",
                            symbol: "arrow.up.left.and.arrow.down.right",
                            isOn: deviceProfile.optionDoubleClickFullScreen,
                            action: { [state] in
                                var updated = state.profile(for: device.id)
                                updated.optionDoubleClickFullScreen.toggle()
                                state.setProfile(updated, for: device.id)
                            }
                        ))

                        camMenu.addItem(makeItem(
                            title: "Shift + Option + Click to Tuck",
                            symbol: "arrow.right.to.line",
                            isOn: deviceProfile.shiftOptionClickToTuck,
                            action: { [state] in
                                var updated = state.profile(for: device.id)
                                updated.shiftOptionClickToTuck.toggle()
                                state.setProfile(updated, for: device.id)
                            }
                        ))
                    })
                }
            }

            submenu.addItem(.separator())

            submenu.addItem(makeItem(
                title: "Cycle All Camera Corners",
                symbol: "pip.swap",
                shortcut: state.shortcut(for: .cycleCameraPosition),
                isEnabled: enabledConnectedCount > 0,
                action: { [state] in state.cycleAllCameraPositions() }
            ))

            submenu.addItem(makeItem(
                title: "Manage Cameras…",
                symbol: "gearshape",
                action: { [weak controller] in
                    controller?.openSettingsWindow(tab: .camera)
                }
            ))
        }
    }

    private func buildVirtualScreenSubmenu(
        state: SessionState,
        vdManager: VirtualDisplayManager,
        isEnabled: Bool
    ) -> NSMenuItem {
        let title = vdManager.isActive ? "Virtual Screen (\(vdManager.activePreset.shortTitle))" : "Virtual Screen"
        return makeSubmenuItem(title: title, symbol: "display", isEnabled: isEnabled) { submenu in
            submenu.addItem(makeItem(
                title: "Enable Virtual Screen",
                symbol: "display",
                isOn: vdManager.isActive,
                action: { [state, vdManager] in
                    if vdManager.isActive {
                        vdManager.disable()
                    } else {
                        vdManager.enable(
                            preset: state.virtualDisplayPreset,
                            autoMirror: state.virtualDisplayAutoMirror,
                            autoHideMenuBar: state.virtualDisplayAutoHideMenuBar,
                            autoHideDock: state.virtualDisplayAutoHideDock
                        )
                    }
                }
            ))

            if let status = vdManager.statusSummary {
                submenu.addItem(makeInfoItem(title: status, symbol: "info.circle"))
            }

            if let error = vdManager.lastError {
                submenu.addItem(makeInfoItem(title: error, symbol: "exclamationmark.triangle"))
            }

            submenu.addItem(.separator())

            for preset in VirtualDisplayPreset.allCases {
                submenu.addItem(makeItem(
                    title: preset.menuTitle,
                    symbol: "sparkles.tv",
                    isOn: state.virtualDisplayPreset == preset,
                    action: { [state, vdManager] in
                        state.virtualDisplayPreset = preset
                        if vdManager.isActive {
                            vdManager.updatePreset(preset, autoMirror: state.virtualDisplayAutoMirror)
                        }
                    }
                ))
            }

            submenu.addItem(.separator())

            submenu.addItem(makeItem(
                title: "Auto-Mirror Mac Display",
                symbol: "rectangle.on.rectangle",
                isOn: state.virtualDisplayAutoMirror,
                action: { [state, vdManager] in
                    let newValue = !state.virtualDisplayAutoMirror
                    state.virtualDisplayAutoMirror = newValue
                    vdManager.setAutoMirror(newValue)
                }
            ))

            submenu.addItem(makeItem(
                title: "Auto-Hide Menu Bar",
                symbol: "menubar.arrow.up.rectangle",
                isOn: state.virtualDisplayAutoHideMenuBar,
                action: { [state, vdManager] in
                    let newValue = !state.virtualDisplayAutoHideMenuBar
                    state.virtualDisplayAutoHideMenuBar = newValue
                    vdManager.setAutoHideDesktopChrome(
                        menuBar: newValue,
                        dock: state.virtualDisplayAutoHideDock
                    )
                }
            ))

            submenu.addItem(makeItem(
                title: "Auto-Hide Dock",
                symbol: "dock.arrow.down.rectangle",
                isOn: state.virtualDisplayAutoHideDock,
                action: { [state, vdManager] in
                    let newValue = !state.virtualDisplayAutoHideDock
                    state.virtualDisplayAutoHideDock = newValue
                    vdManager.setAutoHideDesktopChrome(
                        menuBar: state.virtualDisplayAutoHideMenuBar,
                        dock: newValue
                    )
                }
            ))
        }
    }

    private func buildUtilitiesSubmenu(
        cleaningManager: KeyboardCleaningModeManager
    ) -> NSMenuItem {
        let title = cleaningManager.isActive ? "Utilities (Keyboard Locked)" : "Utilities"
        return makeSubmenuItem(title: title, symbol: "wrench.and.screwdriver", isEnabled: true) { submenu in
            submenu.addItem(makeItem(
                title: "Keyboard Cleaning Mode",
                symbol: cleaningManager.isActive ? "lock.fill" : "keyboard",
                isOn: cleaningManager.isActive,
                action: { [cleaningManager] in
                    cleaningManager.toggle(promptIfNeeded: true)
                }
            ))

            if cleaningManager.isActive {
                submenu.addItem(makeInfoItem(
                    title: "Keyboard disabled — click to unlock",
                    symbol: "info.circle"
                ))
            }

            if let error = cleaningManager.lastError {
                submenu.addItem(makeInfoItem(title: error, symbol: "exclamationmark.triangle"))
                if !cleaningManager.hasAccessibilityPermission {
                    submenu.addItem(makeItem(
                        title: "Open Accessibility Settings…",
                        symbol: "accessibility",
                        action: { [cleaningManager] in
                            cleaningManager.openAccessibilitySettings()
                        }
                    ))
                }
            }

            submenu.addItem(.separator())

            submenu.addItem(makeItem(
                title: "Utilities Settings…",
                symbol: "gearshape",
                action: { [weak controller] in
                    controller?.openSettingsWindow(tab: .utilities)
                }
            ))
        }
    }

    // MARK: - NSMenuItem Factories

    private func makeItem(
        title: String,
        symbol: String? = nil,
        customImage: NSImage? = nil,
        shortcut: KeyShortcut? = nil,
        keyEquivalent: String? = nil,
        keyModifiers: NSEvent.ModifierFlags? = nil,
        isOn: Bool = false,
        isEnabled: Bool = true,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let resolvedKey: String
        let resolvedMods: NSEvent.ModifierFlags
        if let shortcut {
            resolvedKey = Self.menuKeyEquivalent(for: shortcut)
            resolvedMods = Self.menuModifiers(for: shortcut)
        } else {
            resolvedKey = keyEquivalent ?? ""
            resolvedMods = keyModifiers ?? []
        }

        let item = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: resolvedKey)
        item.target = self
        if !resolvedKey.isEmpty {
            item.keyEquivalentModifierMask = resolvedMods
        }
        item.image = customImage ?? symbol.flatMap(Self.symbolImage(named:))
        item.state = isOn ? .on : .off
        item.isEnabled = isEnabled
        item.tag = menuActions.count
        menuActions.append(action)
        return item
    }

    private func makeSubmenuItem(
        title: String,
        symbol: String,
        isEnabled: Bool = true,
        build: (NSMenu) -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = Self.symbolImage(named: symbol)
        item.isEnabled = isEnabled
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        build(submenu)
        item.submenu = submenu
        return item
    }

    private func makeInfoItem(title: String, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = Self.symbolImage(named: symbol)
        item.isEnabled = false
        return item
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        let index = sender.tag
        guard menuActions.indices.contains(index) else { return }
        menuActions[index]()
    }

    // MARK: - Formatting & Image Helpers

    private func recordingButtonTitle(manager: ScreenRecordingManager) -> String {
        switch manager.state {
        case .recording: return "Stop Recording"
        case .starting: return "Starting Recording…"
        case .stopping: return "Saving Recording…"
        default: return "Start Recording"
        }
    }

    private func recordingTargetDisplayLabel(state: SessionState) -> String {
        if state.recordingTargetDisplayID.isEmpty {
            return "Auto"
        }
        return state.connectedDisplays.first(where: { $0.id == state.recordingTargetDisplayID })?.name ?? "Auto"
    }

    private static func statusBarIdleSymbolImage(named name: String) -> NSImage? {
        let cacheKey = "status:\(name)"
        if let cached = symbolImageCache[cacheKey] {
            return cached
        }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: "DemoRig") else {
            return nil
        }
        image.isTemplate = true
        symbolImageCache[cacheKey] = image
        return image
    }

    private static func symbolImage(named name: String) -> NSImage? {
        if let cached = symbolImageCache[name] {
            return cached
        }
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .regular)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = true
        symbolImageCache[name] = image
        return image
    }

    private static func colorSwatchImage(_ color: NSColor) -> NSImage {
        let srgb = color.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        let key = "\(Int((r * 255).rounded()))_\(Int((g * 255).rounded()))_\(Int((b * 255).rounded()))_\(Int((a * 255).rounded()))"
        if let cached = colorSwatchCache[key] {
            if let idx = colorSwatchCacheOrder.firstIndex(of: key) {
                colorSwatchCacheOrder.remove(at: idx)
                colorSwatchCacheOrder.append(key)
            }
            return cached
        }

        let size = NSSize(width: 12, height: 12)
        let image = NSImage(size: size, flipped: false) { rect in
            let inset = rect.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(ovalIn: inset)
            srgb.setFill()
            path.fill()
            NSColor.labelColor.withAlphaComponent(0.25).setStroke()
            path.lineWidth = 0.8
            path.stroke()
            return true
        }
        image.isTemplate = false
        if colorSwatchCache.count >= maxColorSwatchCacheEntries, !colorSwatchCacheOrder.isEmpty {
            let evictedKey = colorSwatchCacheOrder.removeFirst()
            colorSwatchCache.removeValue(forKey: evictedKey)
        }
        colorSwatchCache[key] = image
        colorSwatchCacheOrder.append(key)
        return image
    }

    private static func menuKeyEquivalent(for shortcut: KeyShortcut) -> String {
        guard let equiv = shortcut.keyEquivalent else { return "" }
        return String(equiv.character)
    }

    private static func menuModifiers(for shortcut: KeyShortcut) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (shortcut.carbonModifiers & UInt32(cmdKey)) != 0 { flags.insert(.command) }
        if (shortcut.carbonModifiers & UInt32(shiftKey)) != 0 { flags.insert(.shift) }
        if (shortcut.carbonModifiers & UInt32(optionKey)) != 0 { flags.insert(.option) }
        if (shortcut.carbonModifiers & UInt32(controlKey)) != 0 { flags.insert(.control) }
        return flags
    }
}
