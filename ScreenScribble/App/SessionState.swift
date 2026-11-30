import AppKit
import Carbon.HIToolbox
import Observation
import ServiceManagement
import SwiftUI

// MARK: - Domain Enums

enum AnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case pen
    case sharpie
    case eraser
    case focus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pen: return "Pen"
        case .sharpie: return "Sharpie"
        case .eraser: return "Eraser"
        case .focus: return "Focus"
        }
    }

    var shortTitle: String { title }

    var symbolName: String {
        switch self {
        case .pen: return "pencil.tip"
        case .sharpie: return "highlighter"
        case .eraser: return "eraser.fill"
        case .focus: return "circle.dashed.inset.filled"
        }
    }

    var shortcutBadge: String {
        switch self {
        case .pen: return "1"
        case .sharpie: return "2"
        case .eraser: return "3"
        case .focus: return "4"
        }
    }
}

enum BoardMode: String, CaseIterable, Identifiable, Sendable {
    case transparent
    case whiteboard
    case blackboard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .transparent: return "Transparent"
        case .whiteboard: return "Whiteboard (Light)"
        case .blackboard: return "Blackboard (Dark)"
        }
    }

    var shortTitle: String {
        switch self {
        case .transparent: return "Screen"
        case .whiteboard: return "White"
        case .blackboard: return "Black"
        }
    }

    var symbolName: String {
        switch self {
        case .transparent: return "rectangle.dashed"
        case .whiteboard: return "rectangle.fill"
        case .blackboard: return "rectangle.inset.filled"
        }
    }

    var next: BoardMode {
        switch self {
        case .transparent: return .whiteboard
        case .whiteboard: return .blackboard
        case .blackboard: return .transparent
        }
    }

    var cgColor: CGColor {
        switch self {
        case .transparent:
            return CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        case .whiteboard:
            return CGColor(red: 0.98, green: 0.98, blue: 0.985, alpha: 1.0)
        case .blackboard:
            return CGColor(red: 0.095, green: 0.10, blue: 0.115, alpha: 1.0)
        }
    }
}

enum PenColor: String, CaseIterable, Identifiable, Sendable {
    case red
    case amber
    case blue
    case green
    case purple
    case white
    case black

    var id: String { rawValue }

    var title: String {
        switch self {
        case .red: return "Crimson"
        case .amber: return "Amber"
        case .blue: return "Azure"
        case .green: return "Emerald"
        case .purple: return "Violet"
        case .white: return "White"
        case .black: return "Ink"
        }
    }

    var swiftUIColor: Color { Color(nsColor: nsColor) }

    var nsColor: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 1.0, green: 0.23, blue: 0.28, alpha: 1.0)
        case .amber: return NSColor(srgbRed: 1.0, green: 0.72, blue: 0.06, alpha: 1.0)
        case .blue: return NSColor(srgbRed: 0.14, green: 0.56, blue: 1.0, alpha: 1.0)
        case .green: return NSColor(srgbRed: 0.16, green: 0.80, blue: 0.44, alpha: 1.0)
        case .purple: return NSColor(srgbRed: 0.69, green: 0.36, blue: 1.0, alpha: 1.0)
        case .white: return NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1.0)
        case .black: return NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
        }
    }

    var cgColor: CGColor { nsColor.cgColor }
}

enum PenWidth: String, CaseIterable, Identifiable, Sendable {
    case thin
    case medium
    case thick

    var id: String { rawValue }

    var title: String {
        switch self {
        case .thin: return "Fine"
        case .medium: return "Medium"
        case .thick: return "Bold"
        }
    }

    var shortLabel: String {
        switch self {
        case .thin: return "S"
        case .medium: return "M"
        case .thick: return "L"
        }
    }

    var points: CGFloat {
        switch self {
        case .thin: return 3.0
        case .medium: return 5.5
        case .thick: return 9.5
        }
    }

    var narrower: PenWidth {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), idx > 0 else { return self }
        return all[idx - 1]
    }

    var wider: PenWidth {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), idx + 1 < all.count else { return self }
        return all[idx + 1]
    }
}

enum SharpieColor: String, CaseIterable, Identifiable, Sendable {
    case red
    case cyan
    case lime
    case amber

    var id: String { rawValue }

    var title: String {
        switch self {
        case .red: return "Ruby Red"
        case .cyan: return "Electric Cyan"
        case .lime: return "Neon Lime"
        case .amber: return "Solar Amber"
        }
    }

    var nsColor: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 1.0, green: 0.15, blue: 0.22, alpha: 1.0)
        case .cyan: return NSColor(srgbRed: 0.05, green: 0.84, blue: 1.0, alpha: 1.0)
        case .lime: return NSColor(srgbRed: 0.22, green: 0.96, blue: 0.38, alpha: 1.0)
        case .amber: return NSColor(srgbRed: 1.0, green: 0.72, blue: 0.08, alpha: 1.0)
        }
    }

    var swiftUIColor: Color { Color(nsColor: nsColor) }
    var cgColor: CGColor { nsColor.cgColor }
}

enum FnKeyMode: String, CaseIterable, Identifiable, Sendable {
    case passThrough
    case draw

    var id: String { rawValue }

    var title: String {
        switch self {
        case .passThrough: return "Hold Fn to Pass-Through"
        case .draw: return "Hold Fn to Draw"
        }
    }

    var shortTitle: String {
        switch self {
        case .passThrough: return "Pass-Through"
        case .draw: return "Draw"
        }
    }

    var descriptionText: String {
        switch self {
        case .passThrough:
            return "Draw by default; hold Fn to temporarily click through to apps underneath."
        case .draw:
            return "Pass-through by default; hold Fn whenever you want to draw or spotlight."
        }
    }
}

enum KeystrokeVisualStyle: String, CaseIterable, Identifiable, Sendable {
    case singlePill
    case stack

    var id: String { rawValue }

    var title: String {
        switch self {
        case .singlePill: return "Single Pill"
        case .stack: return "Keystroke Stack"
        }
    }
}

enum KeystrokeLayoutDirection: String, CaseIterable, Identifiable, Sendable {
    case vertical
    case horizontal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .vertical: return "Vertical"
        case .horizontal: return "Horizontal"
        }
    }
}

enum KeystrokePosition: String, CaseIterable, Identifiable, Sendable {
    case bottomLeft
    case bottomCenter
    case bottomRight
    case topLeft
    case topRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomLeft: return "Bottom Left"
        case .bottomCenter: return "Bottom Center"
        case .bottomRight: return "Bottom Right"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        }
    }
}

// MARK: - Configurable Shortcuts

enum ShortcutAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case toggleOverlay
    case toggleKeystrokes
    case pen
    case sharpie
    case eraser
    case focus
    case toggleBoard
    case toggleToolbar
    case togglePassThrough
    case clearCanvas
    case openSettings
    case quit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .toggleOverlay: return "Toggle Overlay (Global)"
        case .toggleKeystrokes: return "Show Keystrokes (Global)"
        case .pen: return "Pen Tool"
        case .sharpie: return "Sharpie Tool"
        case .eraser: return "Eraser Tool"
        case .focus: return "Toggle Focus Spotlight"
        case .toggleBoard: return "Toggle Whiteboard / Board"
        case .toggleToolbar: return "Toggle Floating Toolbar"
        case .togglePassThrough: return "Toggle Pass-Through"
        case .clearCanvas: return "Clear Canvas"
        case .openSettings: return "Settings…"
        case .quit: return "Quit ScreenScribble"
        }
    }

    var requiresModifier: Bool {
        switch self {
        case .toggleOverlay, .toggleKeystrokes, .openSettings, .quit:
            return true
        default:
            return false
        }
    }

    var defaultShortcut: KeyShortcut {
        switch self {
        case .toggleOverlay:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(cmdKey | shiftKey))
        case .toggleKeystrokes:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | shiftKey))
        case .pen:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: 0)
        case .sharpie:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: 0)
        case .eraser:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_E), carbonModifiers: 0)
        case .focus:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_F), carbonModifiers: 0)
        case .toggleBoard:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_W), carbonModifiers: 0)
        case .toggleToolbar:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: 0)
        case .togglePassThrough:
            return KeyShortcut(keyCode: UInt32(kVK_Tab), carbonModifiers: 0)
        case .clearCanvas:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: 0)
        case .openSettings:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_Comma), carbonModifiers: UInt32(cmdKey))
        case .quit:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: UInt32(cmdKey))
        }
    }

    static func action(for tool: AnnotationTool) -> ShortcutAction {
        switch tool {
        case .pen: return .pen
        case .sharpie: return .sharpie
        case .eraser: return .eraser
        case .focus: return .focus
        }
    }
}

struct KeyShortcut: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    static let defaultToggle = ShortcutAction.toggleOverlay.defaultShortcut

    var displayString: String {
        var parts = ""
        if carbonModifiers & UInt32(controlKey) != 0 { parts += "⌃" }
        if carbonModifiers & UInt32(optionKey) != 0 { parts += "⌥" }
        if carbonModifiers & UInt32(shiftKey) != 0 { parts += "⇧" }
        if carbonModifiers & UInt32(cmdKey) != 0 { parts += "⌘" }
        parts += Self.keyLabel(for: keyCode)
        return parts
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var mods: SwiftUI.EventModifiers = []
        if carbonModifiers & UInt32(cmdKey) != 0 { mods.insert(.command) }
        if carbonModifiers & UInt32(shiftKey) != 0 { mods.insert(.shift) }
        if carbonModifiers & UInt32(optionKey) != 0 { mods.insert(.option) }
        if carbonModifiers & UInt32(controlKey) != 0 { mods.insert(.control) }
        return mods
    }

    var keyEquivalent: KeyEquivalent? {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "a"
        case kVK_ANSI_B: return "b"
        case kVK_ANSI_C: return "c"
        case kVK_ANSI_D: return "d"
        case kVK_ANSI_E: return "e"
        case kVK_ANSI_F: return "f"
        case kVK_ANSI_G: return "g"
        case kVK_ANSI_H: return "h"
        case kVK_ANSI_I: return "i"
        case kVK_ANSI_J: return "j"
        case kVK_ANSI_K: return "k"
        case kVK_ANSI_L: return "l"
        case kVK_ANSI_M: return "m"
        case kVK_ANSI_N: return "n"
        case kVK_ANSI_O: return "o"
        case kVK_ANSI_P: return "p"
        case kVK_ANSI_Q: return "q"
        case kVK_ANSI_R: return "r"
        case kVK_ANSI_S: return "s"
        case kVK_ANSI_T: return "t"
        case kVK_ANSI_U: return "u"
        case kVK_ANSI_V: return "v"
        case kVK_ANSI_W: return "w"
        case kVK_ANSI_X: return "x"
        case kVK_ANSI_Y: return "y"
        case kVK_ANSI_Z: return "z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_Grave: return "`"
        case kVK_Tab: return .tab
        case kVK_Space: return .space
        case kVK_Return: return .return
        case kVK_Delete: return .delete
        case kVK_ForwardDelete: return .deleteForward
        case kVK_Escape: return .escape
        case kVK_LeftArrow: return .leftArrow
        case kVK_RightArrow: return .rightArrow
        case kVK_UpArrow: return .upArrow
        case kVK_DownArrow: return .downArrow
        default: return nil
        }
    }

    func matches(event: NSEvent) -> Bool {
        guard UInt32(event.keyCode) == keyCode else { return false }
        let relevant = event.modifierFlags.intersection([.command, .shift, .option, .control])
        return Self.carbonModifiers(from: relevant) == carbonModifiers
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        return result
    }

    static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_Grave: return "`"
        case kVK_Tab: return "⇥"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key(\(keyCode))"
        }
    }
}

typealias HotkeyShortcut = KeyShortcut

extension View {
    @ViewBuilder
    func menuKeyboardShortcut(_ shortcut: KeyShortcut) -> some View {
        if let key = shortcut.keyEquivalent {
            self.keyboardShortcut(key, modifiers: shortcut.eventModifiers)
        } else {
            self
        }
    }
}

// MARK: - SessionState

@MainActor
@Observable
final class SessionState {
    static let focusRadiusRange: ClosedRange<CGFloat> = 40...500

    private enum DefaultsKey {
        static let penColor = "penColor"
        static let penWidth = "penWidth"
        static let sharpieColor = "sharpieColor"
        static let sharpiePersistent = "sharpiePersistent"
        static let sharpieFadeDuration = "sharpieFadeDuration"
        static let focusRadius = "focusRadius"
        static let focusDimOpacity = "focusDimOpacity"
        static let autoClearOnHide = "autoClearOnHide"
        static let pencilOnlyMode = "pencilOnlyMode"
        static let diagnosticLoggingEnabled = "diagnosticLoggingEnabled"
        static let defaultBoardStyle = "defaultBoardStyle"
        static let fnKeyMode = "fnKeyMode"
        static let globalHotkey = "globalHotkey"
        static let customShortcuts = "customShortcuts"
        static let excludedDisplayIDs = "excludedDisplayIDs"
        static let showKeystrokes = "showKeystrokes"
        static let keystrokeStyle = "keystrokeStyle"
        static let keystrokeDirection = "keystrokeDirection"
        static let keystrokeMaxCount = "keystrokeMaxCount"
        static let keystrokeDuration = "keystrokeDuration"
        static let keystrokePosition = "keystrokePosition"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
    }

    private let defaults: UserDefaults

    // Live overlay state
    var isOverlayVisible: Bool = false
    /// Floating toolbar stays hidden on activation by default; controlled via its own toggle / shortcut `T`.
    var isToolbarVisible: Bool = false
    var isPassThrough: Bool = false
    var isFnKeyPressed: Bool = false
    var activeTool: AnnotationTool = .pen {
        didSet {
            if activeTool != .focus {
                lastNonFocusTool = activeTool
            }
        }
    }
    private(set) var lastNonFocusTool: AnnotationTool = .pen
    var boardMode: BoardMode = .transparent
    var canUndo: Bool = false
    var canRedo: Bool = false
    var hasStrokes: Bool = false

    /// Effective click-through state combining manual Pass-Through (`Tab`) and the `Fn` key mode.
    var effectivePassThrough: Bool {
        switch fnKeyMode {
        case .passThrough:
            return isPassThrough || isFnKeyPressed
        case .draw:
            return !isFnKeyPressed
        }
    }

    /// Menu bar icon reflects the active tool while overlay is active, and reverts to `scribble` when hidden.
    var menuBarSymbolName: String {
        isOverlayVisible ? activeTool.symbolName : "scribble"
    }

    // Persisted preferences
    var penColor: PenColor {
        didSet {
            defaults.set(penColor.rawValue, forKey: DefaultsKey.penColor)
            onVisualConfigChanged?()
        }
    }

    var penWidth: PenWidth {
        didSet {
            defaults.set(penWidth.rawValue, forKey: DefaultsKey.penWidth)
            onVisualConfigChanged?()
        }
    }

    var sharpieColor: SharpieColor {
        didSet {
            defaults.set(sharpieColor.rawValue, forKey: DefaultsKey.sharpieColor)
            onVisualConfigChanged?()
        }
    }

    /// When true, Sharpie strokes stay on canvas until erased or cleared; when false, they fade out after `sharpieFadeDuration`.
    var sharpiePersistent: Bool {
        didSet {
            defaults.set(sharpiePersistent, forKey: DefaultsKey.sharpiePersistent)
        }
    }

    var sharpieFadeDuration: Double {
        didSet {
            let clamped = min(max(sharpieFadeDuration, 0.35), 3.0)
            if clamped != sharpieFadeDuration { sharpieFadeDuration = clamped; return }
            defaults.set(sharpieFadeDuration, forKey: DefaultsKey.sharpieFadeDuration)
            onVisualConfigChanged?()
        }
    }

    var focusRadius: CGFloat {
        didSet {
            let clamped = min(max(focusRadius, Self.focusRadiusRange.lowerBound), Self.focusRadiusRange.upperBound)
            if clamped != focusRadius { focusRadius = clamped; return }
            defaults.set(Double(focusRadius), forKey: DefaultsKey.focusRadius)
            onVisualConfigChanged?()
        }
    }

    var focusDimOpacity: Double {
        didSet {
            let clamped = min(max(focusDimOpacity, 0.20), 0.90)
            if clamped != focusDimOpacity { focusDimOpacity = clamped; return }
            defaults.set(focusDimOpacity, forKey: DefaultsKey.focusDimOpacity)
            onVisualConfigChanged?()
        }
    }

    var autoClearOnHide: Bool {
        didSet { defaults.set(autoClearOnHide, forKey: DefaultsKey.autoClearOnHide) }
    }

    /// When enabled, canvas drawing strictly accepts stylus/Apple Pencil (`.tabletPoint`) input
    /// and ignores non-stylus mouse/trackpad clicks.
    var pencilOnlyMode: Bool {
        didSet {
            defaults.set(pencilOnlyMode, forKey: DefaultsKey.pencilOnlyMode)
            DiagnosticLogger.shared.log("state", "pencilOnlyMode", details: "enabled=\(self.pencilOnlyMode)")
        }
    }

    /// Opt-in diagnostic logging for troubleshooting Sidecar/iPad touch, stylus, focus, and overlay issues.
    var diagnosticLoggingEnabled: Bool {
        didSet {
            defaults.set(diagnosticLoggingEnabled, forKey: DefaultsKey.diagnosticLoggingEnabled)
            onDiagnosticLoggingChanged?(diagnosticLoggingEnabled)
        }
    }

    /// Preferred board backdrop when toggling Board Mode on from transparent (light whiteboard or dark blackboard).
    var preferredBoardStyle: BoardMode {
        didSet {
            let normalized: BoardMode = (preferredBoardStyle == .blackboard) ? .blackboard : .whiteboard
            if normalized != preferredBoardStyle { preferredBoardStyle = normalized; return }
            defaults.set(preferredBoardStyle.rawValue, forKey: DefaultsKey.defaultBoardStyle)
        }
    }

    /// Controls whether holding the Fn key enables Pass-Through (draw by default) or enables Draw (pass-through by default).
    var fnKeyMode: FnKeyMode {
        didSet {
            defaults.set(fnKeyMode.rawValue, forKey: DefaultsKey.fnKeyMode)
            onPassThroughChanged?()
        }
    }

    /// Live list of connected displays (refreshed on screen configuration changes).
    var connectedDisplays: [DisplayInfo] = []

    /// Persistent set of display UUIDs excluded from scribbling (all displays enabled by default).
    var excludedDisplayIDs: Set<String> {
        didSet {
            defaults.set(Array(excludedDisplayIDs), forKey: DefaultsKey.excludedDisplayIDs)
            onDisplaySelectionChanged?()
        }
    }

    /// Independently toggleable KeyCastr-style keystroke HUD (works even when drawing overlay is hidden).
    var showKeystrokes: Bool {
        didSet {
            defaults.set(showKeystrokes, forKey: DefaultsKey.showKeystrokes)
            onKeystrokesConfigChanged?()
        }
    }

    var keystrokeStyle: KeystrokeVisualStyle {
        didSet {
            defaults.set(keystrokeStyle.rawValue, forKey: DefaultsKey.keystrokeStyle)
            onKeystrokesConfigChanged?()
        }
    }

    var keystrokeDirection: KeystrokeLayoutDirection {
        didSet {
            defaults.set(keystrokeDirection.rawValue, forKey: DefaultsKey.keystrokeDirection)
            onKeystrokesConfigChanged?()
        }
    }

    var keystrokeMaxCount: Int {
        didSet {
            let clamped = min(max(keystrokeMaxCount, 1), 10)
            if clamped != keystrokeMaxCount { keystrokeMaxCount = clamped; return }
            defaults.set(keystrokeMaxCount, forKey: DefaultsKey.keystrokeMaxCount)
            onKeystrokesConfigChanged?()
        }
    }

    var keystrokeDuration: Double {
        didSet {
            let clamped = min(max(keystrokeDuration, 0.5), 5.0)
            if clamped != keystrokeDuration { keystrokeDuration = clamped; return }
            defaults.set(keystrokeDuration, forKey: DefaultsKey.keystrokeDuration)
            onKeystrokesConfigChanged?()
        }
    }

    var keystrokePosition: KeystrokePosition {
        didSet {
            defaults.set(keystrokePosition.rawValue, forKey: DefaultsKey.keystrokePosition)
            onKeystrokesConfigChanged?()
        }
    }

    /// Persisted flag tracking whether first-install permission onboarding has completed.
    var hasCompletedOnboarding: Bool {
        didSet {
            defaults.set(hasCompletedOnboarding, forKey: DefaultsKey.hasCompletedOnboarding)
        }
    }

    /// Persisted configurable keyboard shortcuts keyed by action.
    var shortcuts: [ShortcutAction: KeyShortcut] {
        didSet {
            let encodedMap = Dictionary(uniqueKeysWithValues: shortcuts.map { ($0.key.rawValue, $0.value) })
            if let data = try? JSONEncoder().encode(encodedMap) {
                defaults.set(data, forKey: DefaultsKey.customShortcuts)
            }
            if let toggle = shortcuts[.toggleOverlay], toggle != oldValue[.toggleOverlay] {
                onHotkeyChanged?(toggle)
            }
            if let ksToggle = shortcuts[.toggleKeystrokes], ksToggle != oldValue[.toggleKeystrokes] {
                onKeystrokesHotkeyChanged?(ksToggle)
            }
        }
    }

    var globalHotkey: KeyShortcut {
        get { shortcut(for: .toggleOverlay) }
        set { setShortcut(newValue, for: .toggleOverlay) }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Non-fatal in unsigned/local debug builds; ignore quietly.
            }
        }
    }

    // Coordinator hooks (set by OverlayWindowManager)
    @ObservationIgnored var onToggleOverlay: (() -> Void)?
    @ObservationIgnored var onShowOverlay: (() -> Void)?
    @ObservationIgnored var onHideOverlay: (() -> Void)?
    @ObservationIgnored var onClearCanvas: (() -> Void)?
    @ObservationIgnored var onUndo: (() -> Void)?
    @ObservationIgnored var onRedo: (() -> Void)?
    @ObservationIgnored var onPassThroughChanged: (() -> Void)?
    @ObservationIgnored var onToolbarVisibilityChanged: (() -> Void)?
    @ObservationIgnored var onToolOrBoardChanged: (() -> Void)?
    @ObservationIgnored var onVisualConfigChanged: (() -> Void)?
    @ObservationIgnored var onHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onKeystrokesHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onDisplaySelectionChanged: (() -> Void)?
    @ObservationIgnored var onKeystrokesConfigChanged: (() -> Void)?
    @ObservationIgnored var onDiagnosticLoggingChanged: ((Bool) -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.penColor = defaults.string(forKey: DefaultsKey.penColor).flatMap(PenColor.init(rawValue:)) ?? .red
        self.penWidth = defaults.string(forKey: DefaultsKey.penWidth).flatMap(PenWidth.init(rawValue:)) ?? .medium
        self.sharpieColor = defaults.string(forKey: DefaultsKey.sharpieColor).flatMap(SharpieColor.init(rawValue:)) ?? .red

        if defaults.object(forKey: DefaultsKey.sharpiePersistent) != nil {
            self.sharpiePersistent = defaults.bool(forKey: DefaultsKey.sharpiePersistent)
        } else {
            self.sharpiePersistent = true
        }

        let savedFade = defaults.double(forKey: DefaultsKey.sharpieFadeDuration)
        self.sharpieFadeDuration = savedFade > 0 ? min(max(savedFade, 0.35), 3.0) : 1.0

        let savedRadius = defaults.double(forKey: DefaultsKey.focusRadius)
        self.focusRadius = savedRadius > 0
            ? CGFloat(min(max(savedRadius, Double(Self.focusRadiusRange.lowerBound)), Double(Self.focusRadiusRange.upperBound)))
            : 135

        let savedDim = defaults.double(forKey: DefaultsKey.focusDimOpacity)
        self.focusDimOpacity = savedDim > 0 ? min(max(savedDim, 0.20), 0.90) : 0.62
        self.autoClearOnHide = defaults.bool(forKey: DefaultsKey.autoClearOnHide)
        self.pencilOnlyMode = defaults.bool(forKey: DefaultsKey.pencilOnlyMode)
        self.diagnosticLoggingEnabled = defaults.bool(forKey: DefaultsKey.diagnosticLoggingEnabled)
        let savedBoard = defaults.string(forKey: DefaultsKey.defaultBoardStyle).flatMap(BoardMode.init(rawValue:))
        self.preferredBoardStyle = (savedBoard == .blackboard) ? .blackboard : .whiteboard
        self.fnKeyMode = defaults.string(forKey: DefaultsKey.fnKeyMode).flatMap(FnKeyMode.init(rawValue:)) ?? .passThrough

        let savedExcluded = defaults.stringArray(forKey: DefaultsKey.excludedDisplayIDs) ?? []
        self.excludedDisplayIDs = Set(savedExcluded)

        self.showKeystrokes = defaults.bool(forKey: DefaultsKey.showKeystrokes)
        self.keystrokeStyle = defaults.string(forKey: DefaultsKey.keystrokeStyle).flatMap(KeystrokeVisualStyle.init(rawValue:)) ?? .stack
        self.keystrokeDirection = defaults.string(forKey: DefaultsKey.keystrokeDirection).flatMap(KeystrokeLayoutDirection.init(rawValue:)) ?? .vertical
        let savedMaxCount = defaults.integer(forKey: DefaultsKey.keystrokeMaxCount)
        self.keystrokeMaxCount = savedMaxCount > 0 ? min(max(savedMaxCount, 1), 10) : 5
        let savedDuration = defaults.double(forKey: DefaultsKey.keystrokeDuration)
        self.keystrokeDuration = savedDuration > 0 ? min(max(savedDuration, 0.5), 5.0) : 1.8
        self.keystrokePosition = defaults.string(forKey: DefaultsKey.keystrokePosition).flatMap(KeystrokePosition.init(rawValue:)) ?? .bottomCenter
        self.hasCompletedOnboarding = defaults.bool(forKey: DefaultsKey.hasCompletedOnboarding)
        self.connectedDisplays = DisplayInfo.connectedDisplays()

        var loadedShortcuts: [ShortcutAction: KeyShortcut] = [:]
        for action in ShortcutAction.allCases {
            loadedShortcuts[action] = action.defaultShortcut
        }
        if let data = defaults.data(forKey: DefaultsKey.customShortcuts),
           let decoded = try? JSONDecoder().decode([String: KeyShortcut].self, from: data) {
            for (raw, value) in decoded {
                if let action = ShortcutAction(rawValue: raw) {
                    loadedShortcuts[action] = value
                }
            }
        } else if let legacyData = defaults.data(forKey: DefaultsKey.globalHotkey),
                  let legacyToggle = try? JSONDecoder().decode(KeyShortcut.self, from: legacyData) {
            loadedShortcuts[.toggleOverlay] = legacyToggle
        }
        self.shortcuts = loadedShortcuts
    }

    // MARK: - Shortcut Helpers

    func shortcut(for action: ShortcutAction) -> KeyShortcut {
        shortcuts[action] ?? action.defaultShortcut
    }

    func setShortcut(_ shortcut: KeyShortcut, for action: ShortcutAction) {
        shortcuts[action] = shortcut
    }

    func resetShortcut(for action: ShortcutAction) {
        shortcuts[action] = action.defaultShortcut
    }

    func resetAllShortcuts() {
        var resetMap: [ShortcutAction: KeyShortcut] = [:]
        for action in ShortcutAction.allCases {
            resetMap[action] = action.defaultShortcut
        }
        shortcuts = resetMap
    }

    var hasCustomShortcuts: Bool {
        ShortcutAction.allCases.contains { shortcut(for: $0) != $0.defaultShortcut }
    }

    // MARK: - Actions

    func toggleOverlay() {
        onToggleOverlay?()
    }

    func showOverlay() {
        onShowOverlay?()
    }

    func hideOverlay() {
        onHideOverlay?()
    }

    func toggleToolbar() {
        setToolbarVisible(!isToolbarVisible)
    }

    func setToolbarVisible(_ visible: Bool) {
        isToolbarVisible = visible
        onToolbarVisibilityChanged?()
    }

    func selectTool(_ tool: AnnotationTool, ensureVisible: Bool = false) {
        let previous = activeTool
        activeTool = tool
        DiagnosticLogger.shared.log(
            "state",
            "selectTool",
            details: "from=\(previous.rawValue) to=\(tool.rawValue) ensureVisible=\(ensureVisible) overlay=\(self.isOverlayVisible) passThrough=\(self.isPassThrough)"
        )
        if isPassThrough {
            isPassThrough = false
            onPassThroughChanged?()
        }
        if ensureVisible && !isOverlayVisible {
            onShowOverlay?()
        } else {
            onToolOrBoardChanged?()
        }
    }

    /// Toggles Focus Spotlight on/off. When turning off, restores the last active non-focus tool.
    func toggleFocus(ensureVisible: Bool = false) {
        DiagnosticLogger.shared.log(
            "state",
            "toggleFocus",
            details: "activeTool=\(self.activeTool.rawValue) lastNonFocus=\(self.lastNonFocusTool.rawValue) passThrough=\(self.isPassThrough) overlay=\(self.isOverlayVisible) ensureVisible=\(ensureVisible)"
        )
        if activeTool == .focus && !isPassThrough && (!ensureVisible || isOverlayVisible) {
            selectTool(lastNonFocusTool, ensureVisible: ensureVisible)
        } else {
            selectTool(.focus, ensureVisible: ensureVisible)
        }
    }

    func setBoardMode(_ mode: BoardMode, ensureVisible: Bool = false) {
        boardMode = mode
        if mode != .transparent {
            preferredBoardStyle = mode
            if mode == .whiteboard && penColor == .white {
                penColor = .black
            } else if mode == .blackboard && penColor == .black {
                penColor = .white
            }
        }
        if ensureVisible && !isOverlayVisible {
            onShowOverlay?()
        } else {
            onToolOrBoardChanged?()
        }
    }

    func toggleBoardMode() {
        if boardMode == .transparent {
            setBoardMode(preferredBoardStyle)
        } else {
            setBoardMode(.transparent)
        }
    }

    func togglePassThrough() {
        isPassThrough.toggle()
        DiagnosticLogger.shared.log("state", "togglePassThrough", details: "isPassThrough=\(self.isPassThrough) effective=\(self.effectivePassThrough)")
        onPassThroughChanged?()
    }

    func setFnKeyMode(_ mode: FnKeyMode) {
        fnKeyMode = mode
        if mode == .draw {
            isPassThrough = false
        }
        DiagnosticLogger.shared.log("state", "setFnKeyMode", details: "mode=\(mode.rawValue) effective=\(self.effectivePassThrough)")
    }

    func setFnKeyPressed(_ pressed: Bool) {
        guard isFnKeyPressed != pressed else { return }
        isFnKeyPressed = pressed
        DiagnosticLogger.shared.log("state", "setFnKeyPressed", details: "pressed=\(pressed) effective=\(self.effectivePassThrough)")
        onPassThroughChanged?()
    }

    func clearCanvas() {
        onClearCanvas?()
    }

    func undo() {
        onUndo?()
    }

    func redo() {
        onRedo?()
    }

    func adjustFocusRadius(by delta: CGFloat) {
        focusRadius = min(max(focusRadius + delta, Self.focusRadiusRange.lowerBound), Self.focusRadiusRange.upperBound)
    }

    /// Selects a color by 1-based number key (1–7 for Pen, 1–4 for Sharpie when Sharpie is active).
    @discardableResult
    func selectColor(numberKey: Int) -> Bool {
        let index = numberKey - 1
        guard index >= 0 else { return false }

        if activeTool == .sharpie {
            let sharpieColors = SharpieColor.allCases
            guard index < sharpieColors.count else { return false }
            sharpieColor = sharpieColors[index]
            return true
        }

        let penColors = PenColor.allCases
        guard index < penColors.count else { return false }
        penColor = penColors[index]
        return true
    }

    func increasePenWidth() {
        penWidth = penWidth.wider
    }

    func decreasePenWidth() {
        penWidth = penWidth.narrower
    }

    // MARK: - Per-Display Selection

    func refreshConnectedDisplays() {
        connectedDisplays = DisplayInfo.connectedDisplays()
    }

    func isDisplayEnabled(_ persistentDisplayID: String) -> Bool {
        !excludedDisplayIDs.contains(persistentDisplayID)
    }

    func setDisplayEnabled(_ enabled: Bool, for persistentDisplayID: String) {
        if enabled {
            excludedDisplayIDs.remove(persistentDisplayID)
        } else {
            excludedDisplayIDs.insert(persistentDisplayID)
        }
    }

    func enableAllDisplays() {
        excludedDisplayIDs.removeAll()
    }

    var enabledDisplayCount: Int {
        connectedDisplays.filter { isDisplayEnabled($0.id) }.count
    }

    func toggleKeystrokes() {
        showKeystrokes.toggle()
    }
}
