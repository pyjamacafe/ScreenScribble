import AppKit
import Carbon.HIToolbox
import Observation
import ServiceManagement
import SwiftUI

// MARK: - Domain Enums

enum AnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case pen
    case sharpie
    case fill
    case eraser
    case select
    case focus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pen: return "Pen"
        case .sharpie: return "Sharpie"
        case .fill: return "Fill"
        case .eraser: return "Eraser"
        case .select: return "Select"
        case .focus: return "Focus"
        }
    }

    var shortTitle: String { title }

    var symbolName: String {
        switch self {
        case .pen: return "pencil.tip"
        case .sharpie: return "highlighter"
        case .fill: return "drop.fill"
        case .eraser: return "eraser.fill"
        case .select: return "rectangle.dashed"
        case .focus: return "circle.dashed.inset.filled"
        }
    }

    var shortcutBadge: String {
        switch self {
        case .pen: return "1"
        case .sharpie: return "2"
        case .fill: return "3"
        case .eraser: return "4"
        case .select: return "5"
        case .focus: return "6"
        }
    }
}

struct BoardScene: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var centerX: Double
    var centerY: Double
    var scale: Double

    init(id: UUID = UUID(), name: String, centerX: Double, centerY: Double, scale: Double = 1.0) {
        self.id = id
        self.name = name
        self.centerX = centerX
        self.centerY = centerY
        self.scale = scale
    }
}

enum BoardPattern: String, CaseIterable, Identifiable, Codable, Sendable {
    case dots
    case grid
    case ruled
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dots: return "Dots"
        case .grid: return "Grid"
        case .ruled: return "Ruled"
        case .none: return "None"
        }
    }

    var symbolName: String {
        switch self {
        case .dots: return "circle.grid.3x3"
        case .grid: return "squareshape.split.3x3"
        case .ruled: return "line.3.horizontal"
        case .none: return "rectangle"
        }
    }

    var next: BoardPattern {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .dots }
        return all[(idx + 1) % all.count]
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

    var id: String { rawValue }

    var title: String {
        switch self {
        case .red: return "Crimson"
        case .amber: return "Amber"
        case .blue: return "Azure"
        case .green: return "Emerald"
        case .purple: return "Violet"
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
        }
    }

    var cgColor: CGColor { nsColor.cgColor }
}

struct BoardPaletteColor: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    init(id: UUID = UUID(), name: String, red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.id = id
        self.name = name
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var cgColor: CGColor {
        nsColor.cgColor
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var cacheKey: String {
        String(format: "%.3f_%.3f_%.3f_%.3f", red, green, blue, alpha)
    }

    static let defaultPalette: [BoardPaletteColor] = [
        BoardPaletteColor(name: "Ink Black", red: 0.11, green: 0.13, blue: 0.16),
        BoardPaletteColor(name: "Crimson", red: 0.90, green: 0.22, blue: 0.27),
        BoardPaletteColor(name: "Cobalt", red: 0.11, green: 0.44, blue: 0.91),
        BoardPaletteColor(name: "Emerald", red: 0.12, green: 0.62, blue: 0.35),
        BoardPaletteColor(name: "Amber", red: 0.91, green: 0.57, blue: 0.05),
        BoardPaletteColor(name: "Violet", red: 0.48, green: 0.25, blue: 0.89)
    ]

    static func fromSwiftUIColor(_ color: Color, id: UUID = UUID(), name: String = "Custom") -> BoardPaletteColor {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.black
        return BoardPaletteColor(
            id: id,
            name: name,
            red: Double(ns.redComponent),
            green: Double(ns.greenComponent),
            blue: Double(ns.blueComponent),
            alpha: Double(ns.alphaComponent)
        )
    }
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
        case .thin: return 1.5
        case .medium: return 2.0
        case .thick: return 3.0
        }
    }

    var displayPoints: String {
        switch self {
        case .thin: return "1.5 pt"
        case .medium: return "2 pt"
        case .thick: return "3 pt"
        }
    }

    var previewDotDiameter: CGFloat {
        switch self {
        case .thin: return 5.0
        case .medium: return 7.5
        case .thick: return 10.5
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
    case toggleCamera
    case cycleCameraPosition
    case pen
    case sharpie
    case fill
    case eraser
    case select
    case focus
    case toggleBoard
    case cycleBoardPattern
    case captureScene
    case toggleToolbar
    case clearCanvas
    case openSettings
    case quit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .toggleOverlay: return "Toggle Overlay (Global)"
        case .toggleKeystrokes: return "Show Keystrokes (Global)"
        case .toggleCamera: return "Show Camera Overlay (Global)"
        case .cycleCameraPosition: return "Cycle Camera Corner (Global)"
        case .pen: return "Pen Tool"
        case .sharpie: return "Sharpie Tool"
        case .fill: return "Flood Fill Tool"
        case .eraser: return "Eraser Tool"
        case .select: return "Selection Tool"
        case .focus: return "Toggle Focus Spotlight"
        case .toggleBoard: return "Toggle Whiteboard / Board"
        case .cycleBoardPattern: return "Cycle Board Background"
        case .captureScene: return "Capture Whiteboard Scene"
        case .toggleToolbar: return "Toggle Floating Toolbar"
        case .clearCanvas: return "Clear Canvas"
        case .openSettings: return "Settings…"
        case .quit: return "Quit ScreenScribble"
        }
    }

    var requiresModifier: Bool {
        switch self {
        case .toggleOverlay, .toggleKeystrokes, .toggleCamera, .cycleCameraPosition, .openSettings, .quit:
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
        case .toggleCamera:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: UInt32(cmdKey | shiftKey))
        case .cycleCameraPosition:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey | optionKey))
        case .pen:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: 0)
        case .sharpie:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: 0)
        case .fill:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_F), carbonModifiers: 0)
        case .eraser:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_E), carbonModifiers: 0)
        case .select:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(shiftKey))
        case .focus:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_F), carbonModifiers: UInt32(shiftKey))
        case .toggleBoard:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_W), carbonModifiers: 0)
        case .cycleBoardPattern:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_B), carbonModifiers: 0)
        case .captureScene:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_X), carbonModifiers: UInt32(shiftKey))
        case .toggleToolbar:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: 0)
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
        case .fill: return .fill
        case .eraser: return .eraser
        case .select: return .select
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

struct SavedSubControlState: Codable, Equatable, Sendable {
    var annotations: Bool = false
    var keystrokes: Bool = false
    var camera: Bool = false
    var virtualDisplay: Bool = false
}

struct IgnoredKeystrokeApp: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    let name: String
    let bundlePath: String?
}

// MARK: - SessionState

@MainActor
@Observable
final class SessionState {
    static let focusRadiusRange: ClosedRange<CGFloat> = 40...500

    private enum DefaultsKey {
        static let penColor = "penColor"
        static let boardPalette = "boardPalette"
        static let selectedBoardPaletteIndex = "selectedBoardPaletteIndex"
        static let penWidth = "penWidth"
        static let sharpieColor = "sharpieColor"
        static let sharpiePersistent = "sharpiePersistent"
        static let sharpieFadeDuration = "sharpieFadeDuration"
        static let focusRadius = "focusRadius"
        static let focusDimOpacity = "focusDimOpacity"
        static let autoClearOnHide = "autoClearOnHide"
        static let pencilOnlyMode = "pencilOnlyMode"
        static let pencilOnlyDisplayIDs = "pencilOnlyDisplayIDs"
        static let diagnosticLoggingEnabled = "diagnosticLoggingEnabled"
        static let defaultBoardStyle = "defaultBoardStyle"
        static let boardPattern = "boardPattern"
        static let whiteboardAutoSaveEnabled = "whiteboardAutoSaveEnabled"
        static let whiteboardSaveDirectoryPath = "whiteboardSaveDirectoryPath"
        static let globalHotkey = "globalHotkey"
        static let customShortcuts = "customShortcuts"
        static let excludedDisplayIDs = "excludedDisplayIDs"
        static let showKeystrokes = "showKeystrokes"
        static let keystrokeMaxCount = "keystrokeMaxCount"
        static let keystrokeDuration = "keystrokeDuration"
        static let keystrokePosition = "keystrokePosition"
        static let keystrokeIgnoredApps = "keystrokeIgnoredApps"
        static let showCameraOverlay = "showCameraOverlay"
        static let enabledCameraIDs = "enabledCameraIDs"
        static let selectedCameraID = "selectedCameraID"
        static let cameraProfiles = "cameraProfiles"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let virtualDisplayPreset = "virtualDisplayPreset"
        static let virtualDisplayAutoMirror = "virtualDisplayAutoMirror"
        static let isAppEnabled = "isAppEnabled"
        static let savedSubControlState = "savedSubControlState"
        static let fillOpacity = "fillOpacity"
    }

    private let defaults: UserDefaults

    // Live overlay state
    var isOverlayVisible: Bool = false
    /// Floating toolbar stays hidden on activation by default; controlled via its own toggle / shortcut `T`.
    var isToolbarVisible: Bool = false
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
    var hasBoardStrokes: Bool = false
    var boardScenes: [BoardScene] = []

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

    /// Separate customizable pen color palette used on Whiteboard / Blackboard surfaces.
    var boardPalette: [BoardPaletteColor] {
        didSet {
            if boardPalette.isEmpty {
                boardPalette = BoardPaletteColor.defaultPalette
                return
            }
            if selectedBoardPaletteIndex >= boardPalette.count {
                selectedBoardPaletteIndex = max(0, boardPalette.count - 1)
            }
            if let data = try? JSONEncoder().encode(boardPalette) {
                defaults.set(data, forKey: DefaultsKey.boardPalette)
            }
            onVisualConfigChanged?()
        }
    }

    var selectedBoardPaletteIndex: Int {
        didSet {
            let clamped = min(max(selectedBoardPaletteIndex, 0), max(0, boardPalette.count - 1))
            if clamped != selectedBoardPaletteIndex { selectedBoardPaletteIndex = clamped; return }
            defaults.set(selectedBoardPaletteIndex, forKey: DefaultsKey.selectedBoardPaletteIndex)
            onVisualConfigChanged?()
        }
    }

    var activeBoardPenColor: BoardPaletteColor {
        let idx = min(max(selectedBoardPaletteIndex, 0), max(0, boardPalette.count - 1))
        return boardPalette.indices.contains(idx) ? boardPalette[idx] : BoardPaletteColor.defaultPalette[0]
    }

    var activePenNSColor: NSColor {
        boardMode == .transparent ? penColor.nsColor : activeBoardPenColor.nsColor
    }

    var activePenCGColor: CGColor {
        activePenNSColor.cgColor
    }

    var activePenSwiftUIColor: Color {
        boardMode == .transparent ? penColor.swiftUIColor : activeBoardPenColor.swiftUIColor
    }

    var penWidth: PenWidth {
        didSet {
            defaults.set(penWidth.rawValue, forKey: DefaultsKey.penWidth)
            onVisualConfigChanged?()
        }
    }

    /// Fill opacity for the Flood Fill tool (0.15...1.0).
    var fillOpacity: Double {
        didSet {
            let clamped = min(max(fillOpacity, 0.15), 1.0)
            if clamped != fillOpacity { fillOpacity = clamped; return }
            defaults.set(fillOpacity, forKey: DefaultsKey.fillOpacity)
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

    var virtualDisplayPreset: VirtualDisplayPreset {
        didSet { defaults.set(virtualDisplayPreset.rawValue, forKey: DefaultsKey.virtualDisplayPreset) }
    }

    var virtualDisplayAutoMirror: Bool {
        didSet { defaults.set(virtualDisplayAutoMirror, forKey: DefaultsKey.virtualDisplayAutoMirror) }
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

    /// Background pattern rendered on Whiteboard / Blackboard (Dots, Grid, Ruled, or None).
    var boardPattern: BoardPattern {
        didSet {
            defaults.set(boardPattern.rawValue, forKey: DefaultsKey.boardPattern)
            onToolOrBoardChanged?()
        }
    }

    /// Automatically saves each whiteboard session as a Tissue Box `.wb` file into `whiteboardSaveDirectoryPath`.
    var whiteboardAutoSaveEnabled: Bool {
        didSet {
            defaults.set(whiteboardAutoSaveEnabled, forKey: DefaultsKey.whiteboardAutoSaveEnabled)
        }
    }

    /// Dedicated directory where `.wb` whiteboard sessions are auto-saved (empty = default `~/Documents/ScreenScribble Whiteboards`).
    var whiteboardSaveDirectoryPath: String {
        didSet {
            defaults.set(whiteboardSaveDirectoryPath, forKey: DefaultsKey.whiteboardSaveDirectoryPath)
        }
    }

    static var defaultWhiteboardSaveDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        return docs.appendingPathComponent("ScreenScribble Whiteboards", isDirectory: true)
    }

    var resolvedWhiteboardSaveDirectoryURL: URL {
        let trimmed = whiteboardSaveDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Self.defaultWhiteboardSaveDirectoryURL
        }
        return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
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

    /// Persistent set of display UUIDs locked to Apple Pencil / stylus input only (e.g., Sidecar iPad).
    var pencilOnlyDisplayIDs: Set<String> {
        didSet {
            defaults.set(Array(pencilOnlyDisplayIDs), forKey: DefaultsKey.pencilOnlyDisplayIDs)
            DiagnosticLogger.shared.log("state", "pencilOnlyDisplays", details: "count=\(self.pencilOnlyDisplayIDs.count)")
        }
    }

    /// Independently toggleable KeyCastr-style keystroke HUD (works even when drawing overlay is hidden).
    var showKeystrokes: Bool {
        didSet {
            defaults.set(showKeystrokes, forKey: DefaultsKey.showKeystrokes)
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

    /// Applications whose keystrokes are never displayed by the Keystroke HUD.
    var keystrokeIgnoredApps: [IgnoredKeystrokeApp] {
        didSet {
            if let data = try? JSONEncoder().encode(keystrokeIgnoredApps) {
                defaults.set(data, forKey: DefaultsKey.keystrokeIgnoredApps)
            }
            onKeystrokesConfigChanged?()
        }
    }

    var ignoredKeystrokeBundleIDs: Set<String> {
        Set(keystrokeIgnoredApps.map(\.bundleIdentifier))
    }

    // MARK: - Camera Overlay Preferences

    /// Master toggle for floating camera overlays (draws above annotations).
    var showCameraOverlay: Bool {
        didSet {
            defaults.set(showCameraOverlay, forKey: DefaultsKey.showCameraOverlay)
            onCameraConfigChanged?()
        }
    }

    /// Ordered list of enabled camera `AVCaptureDevice.uniqueID`s (supports multiple simultaneous cameras).
    /// When empty and `showCameraOverlay` is turned on, falls back to the system default camera.
    var enabledCameraIDs: [String] {
        didSet {
            defaults.set(enabledCameraIDs, forKey: DefaultsKey.enabledCameraIDs)
            onCameraConfigChanged?()
        }
    }

    /// Camera ID currently selected for configuration in Settings → Camera.
    var editingCameraID: String {
        didSet {
            defaults.set(editingCameraID, forKey: DefaultsKey.selectedCameraID)
        }
    }

    /// Per-camera profiles (aspect ratio, shape, edge style, size, mirror, zoom, position, hover) keyed by camera `uniqueID`.
    var cameraProfiles: [String: CameraDeviceProfile] {
        didSet {
            if let data = try? JSONEncoder().encode(cameraProfiles) {
                defaults.set(data, forKey: DefaultsKey.cameraProfiles)
            }
            onCameraConfigChanged?()
        }
    }

    /// Master power switch for ScreenScribble. When disabled, all sub-controls (annotations, keystrokes,
    /// camera overlays, virtual display) and global hotkeys are suspended, and their last active state is
    /// restored when re-enabled.
    var isAppEnabled: Bool {
        didSet {
            defaults.set(isAppEnabled, forKey: DefaultsKey.isAppEnabled)
            onAppEnabledChanged?(isAppEnabled)
        }
    }

    /// Snapshot of which sub-controls were active before ScreenScribble was disabled.
    var savedSubControlState: SavedSubControlState {
        didSet {
            if let data = try? JSONEncoder().encode(savedSubControlState) {
                defaults.set(data, forKey: DefaultsKey.savedSubControlState)
            }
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
            if let camToggle = shortcuts[.toggleCamera], camToggle != oldValue[.toggleCamera] {
                onCameraHotkeyChanged?(camToggle)
            }
            if let camCycle = shortcuts[.cycleCameraPosition], camCycle != oldValue[.cycleCameraPosition] {
                onCameraCyclePositionHotkeyChanged?(camCycle)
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
    @ObservationIgnored var onClearWhiteboard: (() -> Void)?
    @ObservationIgnored var onSaveWhiteboardPDF: (() -> Void)?
    @ObservationIgnored var onCaptureBoardScene: (() -> Void)?
    @ObservationIgnored var onNavigateToBoardScene: ((UUID) -> Void)?
    @ObservationIgnored var onDeleteBoardScene: ((UUID) -> Void)?
    @ObservationIgnored var onUndo: (() -> Void)?
    @ObservationIgnored var onRedo: (() -> Void)?
    @ObservationIgnored var onToolbarVisibilityChanged: (() -> Void)?
    @ObservationIgnored var onToolOrBoardChanged: (() -> Void)?
    @ObservationIgnored var onVisualConfigChanged: (() -> Void)?
    @ObservationIgnored var onHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onKeystrokesHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onCameraHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onCameraCyclePositionHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onDisplaySelectionChanged: (() -> Void)?
    @ObservationIgnored var onKeystrokesConfigChanged: (() -> Void)?
    @ObservationIgnored var onCameraConfigChanged: (() -> Void)?
    @ObservationIgnored var onCameraPositionChanged: ((String?, Bool) -> Void)?
    @ObservationIgnored var onAppEnabledChanged: ((Bool) -> Void)?
    @ObservationIgnored var onDiagnosticLoggingChanged: ((Bool) -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.penColor = defaults.string(forKey: DefaultsKey.penColor).flatMap(PenColor.init(rawValue:)) ?? .red
        let loadedPalette: [BoardPaletteColor]
        if let paletteData = defaults.data(forKey: DefaultsKey.boardPalette),
           let decodedPalette = try? JSONDecoder().decode([BoardPaletteColor].self, from: paletteData),
           !decodedPalette.isEmpty {
            loadedPalette = decodedPalette
        } else {
            loadedPalette = BoardPaletteColor.defaultPalette
        }
        self.boardPalette = loadedPalette
        let savedPaletteIdx = defaults.integer(forKey: DefaultsKey.selectedBoardPaletteIndex)
        self.selectedBoardPaletteIndex = min(max(savedPaletteIdx, 0), max(0, loadedPalette.count - 1))
        self.penWidth = defaults.string(forKey: DefaultsKey.penWidth).flatMap(PenWidth.init(rawValue:)) ?? .medium
        let savedFillOpacity = defaults.double(forKey: DefaultsKey.fillOpacity)
        self.fillOpacity = savedFillOpacity > 0 ? min(max(savedFillOpacity, 0.15), 1.0) : 0.75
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
        self.boardPattern = defaults.string(forKey: DefaultsKey.boardPattern).flatMap(BoardPattern.init(rawValue:)) ?? .dots
        if defaults.object(forKey: DefaultsKey.whiteboardAutoSaveEnabled) != nil {
            self.whiteboardAutoSaveEnabled = defaults.bool(forKey: DefaultsKey.whiteboardAutoSaveEnabled)
        } else {
            self.whiteboardAutoSaveEnabled = true
        }
        self.whiteboardSaveDirectoryPath = defaults.string(forKey: DefaultsKey.whiteboardSaveDirectoryPath) ?? ""

        let savedExcluded = defaults.stringArray(forKey: DefaultsKey.excludedDisplayIDs) ?? []
        self.excludedDisplayIDs = Set(savedExcluded)

        let savedPencilOnlyDisplays = defaults.stringArray(forKey: DefaultsKey.pencilOnlyDisplayIDs) ?? []
        self.pencilOnlyDisplayIDs = Set(savedPencilOnlyDisplays)

        self.showKeystrokes = defaults.bool(forKey: DefaultsKey.showKeystrokes)
        let savedMaxCount = defaults.integer(forKey: DefaultsKey.keystrokeMaxCount)
        self.keystrokeMaxCount = savedMaxCount > 0 ? min(max(savedMaxCount, 1), 10) : 5
        let savedDuration = defaults.double(forKey: DefaultsKey.keystrokeDuration)
        self.keystrokeDuration = savedDuration > 0 ? min(max(savedDuration, 0.5), 5.0) : 1.8
        self.keystrokePosition = defaults.string(forKey: DefaultsKey.keystrokePosition).flatMap(KeystrokePosition.init(rawValue:)) ?? .bottomCenter
        if let ignoredData = defaults.data(forKey: DefaultsKey.keystrokeIgnoredApps),
           let decodedIgnored = try? JSONDecoder().decode([IgnoredKeystrokeApp].self, from: ignoredData) {
            self.keystrokeIgnoredApps = decodedIgnored
        } else {
            self.keystrokeIgnoredApps = []
        }

        self.showCameraOverlay = defaults.bool(forKey: DefaultsKey.showCameraOverlay)
        let legacySelectedID = defaults.string(forKey: DefaultsKey.selectedCameraID) ?? ""
        if let savedEnabled = defaults.stringArray(forKey: DefaultsKey.enabledCameraIDs) {
            self.enabledCameraIDs = savedEnabled
        } else if !legacySelectedID.isEmpty {
            self.enabledCameraIDs = [legacySelectedID]
        } else {
            self.enabledCameraIDs = []
        }
        self.editingCameraID = legacySelectedID
        if let profileData = defaults.data(forKey: DefaultsKey.cameraProfiles),
           let decodedProfiles = try? JSONDecoder().decode([String: CameraDeviceProfile].self, from: profileData) {
            self.cameraProfiles = decodedProfiles.mapValues { $0.clamped() }
        } else {
            self.cameraProfiles = [:]
        }

        if defaults.object(forKey: DefaultsKey.isAppEnabled) != nil {
            self.isAppEnabled = defaults.bool(forKey: DefaultsKey.isAppEnabled)
        } else {
            self.isAppEnabled = true
        }
        if let savedData = defaults.data(forKey: DefaultsKey.savedSubControlState),
           let decodedSaved = try? JSONDecoder().decode(SavedSubControlState.self, from: savedData) {
            self.savedSubControlState = decodedSaved
        } else {
            self.savedSubControlState = SavedSubControlState()
        }

        self.hasCompletedOnboarding = defaults.bool(forKey: DefaultsKey.hasCompletedOnboarding)
        self.virtualDisplayPreset = defaults.string(forKey: DefaultsKey.virtualDisplayPreset)
            .flatMap(VirtualDisplayPreset.init(rawValue:)) ?? .fhd1080
        if defaults.object(forKey: DefaultsKey.virtualDisplayAutoMirror) != nil {
            self.virtualDisplayAutoMirror = defaults.bool(forKey: DefaultsKey.virtualDisplayAutoMirror)
        } else {
            self.virtualDisplayAutoMirror = true
        }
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
        if tool == .focus && boardMode != .transparent {
            return
        }
        let previous = activeTool
        activeTool = tool
        DiagnosticLogger.shared.log(
            "state",
            "selectTool",
            details: "from=\(previous.rawValue) to=\(tool.rawValue) ensureVisible=\(ensureVisible) overlay=\(self.isOverlayVisible)"
        )
        if ensureVisible && !isOverlayVisible {
            onShowOverlay?()
        } else {
            onToolOrBoardChanged?()
        }
    }

    /// Toggles Focus Spotlight on/off (screen annotation mode only). When turning off, restores the last active non-focus tool.
    func toggleFocus(ensureVisible: Bool = false) {
        guard boardMode == .transparent else { return }
        DiagnosticLogger.shared.log(
            "state",
            "toggleFocus",
            details: "activeTool=\(self.activeTool.rawValue) lastNonFocus=\(self.lastNonFocusTool.rawValue) overlay=\(self.isOverlayVisible) ensureVisible=\(ensureVisible)"
        )
        if activeTool == .focus && (!ensureVisible || isOverlayVisible) {
            selectTool(lastNonFocusTool, ensureVisible: ensureVisible)
        } else {
            selectTool(.focus, ensureVisible: ensureVisible)
        }
    }

    func setBoardMode(_ mode: BoardMode, ensureVisible: Bool = false) {
        boardMode = mode
        if mode != .transparent {
            preferredBoardStyle = mode
            if activeTool == .focus {
                activeTool = lastNonFocusTool
            }
        }
        if ensureVisible && !isOverlayVisible {
            onShowOverlay?()
        } else {
            onToolOrBoardChanged?()
        }
    }

    func cycleBoardPattern() {
        boardPattern = boardPattern.next
    }

    func toggleBoardMode() {
        if boardMode == .transparent {
            setBoardMode(preferredBoardStyle)
        } else {
            setBoardMode(.transparent)
        }
    }

    func clearCanvas() {
        onClearCanvas?()
    }

    func clearWhiteboard() {
        onClearWhiteboard?()
    }

    func saveWhiteboardAsPDF() {
        onSaveWhiteboardPDF?()
    }

    func captureBoardScene() {
        onCaptureBoardScene?()
    }

    func navigateToBoardScene(id: UUID) {
        onNavigateToBoardScene?(id)
    }

    func deleteBoardScene(id: UUID) {
        onDeleteBoardScene?(id)
    }

    func updateBoardPaletteColor(at index: Int, color: Color) {
        guard boardPalette.indices.contains(index) else { return }
        let existing = boardPalette[index]
        boardPalette[index] = BoardPaletteColor.fromSwiftUIColor(color, id: existing.id, name: existing.name)
    }

    func addBoardPaletteColor(_ color: Color = Color(red: 0.08, green: 0.65, blue: 0.72), name: String? = nil) {
        guard boardPalette.count < 9 else { return }
        let label = name ?? "Color \(boardPalette.count + 1)"
        let entry = BoardPaletteColor.fromSwiftUIColor(color, name: label)
        boardPalette.append(entry)
        selectedBoardPaletteIndex = boardPalette.count - 1
    }

    func removeBoardPaletteColor(at index: Int) {
        guard boardPalette.count > 1, boardPalette.indices.contains(index) else { return }
        boardPalette.remove(at: index)
        if selectedBoardPaletteIndex >= boardPalette.count {
            selectedBoardPaletteIndex = boardPalette.count - 1
        }
    }

    func resetBoardPalette() {
        boardPalette = BoardPaletteColor.defaultPalette
        selectedBoardPaletteIndex = 0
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

    /// Selects a color by 1-based number key (1–5 for Pen, 1–4 for Sharpie when Sharpie is active).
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

        if boardMode != .transparent {
            guard index < boardPalette.count else { return false }
            selectedBoardPaletteIndex = index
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

    func isPencilOnly(for persistentDisplayID: String) -> Bool {
        pencilOnlyMode || (!persistentDisplayID.isEmpty && pencilOnlyDisplayIDs.contains(persistentDisplayID))
    }

    func isDisplayPencilOnly(_ persistentDisplayID: String) -> Bool {
        pencilOnlyDisplayIDs.contains(persistentDisplayID)
    }

    func setPencilOnly(_ enabled: Bool, for persistentDisplayID: String) {
        if enabled {
            pencilOnlyDisplayIDs.insert(persistentDisplayID)
        } else {
            pencilOnlyDisplayIDs.remove(persistentDisplayID)
        }
    }

    var enabledDisplayCount: Int {
        connectedDisplays.filter { isDisplayEnabled($0.id) }.count
    }

    func toggleKeystrokes() {
        showKeystrokes.toggle()
    }

    func addIgnoredKeystrokeApp(_ app: IgnoredKeystrokeApp) {
        let trimmedID = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return }
        guard !keystrokeIgnoredApps.contains(where: { $0.bundleIdentifier == trimmedID }) else { return }
        let normalized = IgnoredKeystrokeApp(
            bundleIdentifier: trimmedID,
            name: app.name.isEmpty ? trimmedID : app.name,
            bundlePath: app.bundlePath
        )
        keystrokeIgnoredApps = (keystrokeIgnoredApps + [normalized])
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func removeIgnoredKeystrokeApp(bundleIdentifier: String) {
        keystrokeIgnoredApps.removeAll { $0.bundleIdentifier == bundleIdentifier }
    }

    func clearIgnoredKeystrokeApps() {
        keystrokeIgnoredApps.removeAll()
    }

    // MARK: - Camera Overlay Helpers

    static let defaultCameraProfileKey = "default"

    func isCameraEnabled(_ cameraID: String) -> Bool {
        enabledCameraIDs.contains(cameraID)
    }

    func setCameraEnabled(_ enabled: Bool, for cameraID: String) {
        guard !cameraID.isEmpty else { return }
        if enabled {
            if !enabledCameraIDs.contains(cameraID) {
                // Assign an unoccupied default corner if this camera has no saved profile yet
                if cameraProfiles[cameraID] == nil {
                    let usedPositions = Set(enabledCameraIDs.map { profile(for: $0).position })
                    let preferredCorner = CameraSmartPosition.cornerCycleOrder.first { !usedPositions.contains($0) }
                        ?? CameraSmartPosition.allCases.first { !usedPositions.contains($0) }
                        ?? .bottomRight
                    var newProfile = CameraDeviceProfile.default
                    newProfile.position = preferredCorner
                    cameraProfiles[cameraID] = newProfile
                }
                enabledCameraIDs.append(cameraID)
            }
            if editingCameraID.isEmpty {
                editingCameraID = cameraID
            }
        } else {
            enabledCameraIDs.removeAll { $0 == cameraID }
        }
    }

    func toggleCameraEnabled(_ cameraID: String) {
        setCameraEnabled(!isCameraEnabled(cameraID), for: cameraID)
    }

    func profile(for cameraID: String) -> CameraDeviceProfile {
        let key = cameraID.isEmpty ? Self.defaultCameraProfileKey : cameraID
        return (cameraProfiles[key] ?? .default).clamped()
    }

    func setProfile(_ profile: CameraDeviceProfile, for cameraID: String) {
        let key = cameraID.isEmpty ? Self.defaultCameraProfileKey : cameraID
        cameraProfiles[key] = profile.clamped()
    }

    func resetProfile(for cameraID: String) {
        let key = cameraID.isEmpty ? Self.defaultCameraProfileKey : cameraID
        cameraProfiles.removeValue(forKey: key)
    }

    func toggleCameraOverlay() {
        showCameraOverlay.toggle()
    }

    func snapCamera(_ cameraID: String, to position: CameraSmartPosition) {
        var updated = profile(for: cameraID)
        updated.position = position
        updated.customOrigin = nil
        setProfile(updated, for: cameraID)
        onCameraPositionChanged?(cameraID, true)
    }

    func cycleCameraPosition(for cameraID: String) {
        let current = profile(for: cameraID)
        let next = current.customOrigin != nil ? current.position : current.position.nextCorner
        snapCamera(cameraID, to: next)
    }

    func cycleAllCameraPositions() {
        let targets = enabledCameraIDs.isEmpty ? [Self.defaultCameraProfileKey] : enabledCameraIDs
        for id in targets {
            let current = profile(for: id)
            var updated = current
            updated.position = current.customOrigin != nil ? current.position : current.position.nextCorner
            updated.customOrigin = nil
            cameraProfiles[id] = updated.clamped()
        }
        onCameraPositionChanged?(nil, true)
    }

    func commitCameraDrag(for cameraID: String, origin: CGPoint, snappedPosition: CameraSmartPosition?) {
        var updated = profile(for: cameraID)
        if let snappedPosition {
            updated.position = snappedPosition
            updated.customOrigin = nil
        } else {
            updated.customOrigin = origin
        }
        setProfile(updated, for: cameraID)
    }
}
