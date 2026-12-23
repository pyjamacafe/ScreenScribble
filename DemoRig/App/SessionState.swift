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
        cgColor(warmPaper: false)
    }

    func cgColor(warmPaper: Bool) -> CGColor {
        switch self {
        case .transparent:
            return CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        case .whiteboard:
            if warmPaper {
                return CGColor(srgbRed: 250.0 / 255.0, green: 245.0 / 255.0, blue: 235.0 / 255.0, alpha: 1.0)
            }
            return CGColor(red: 0.98, green: 0.98, blue: 0.985, alpha: 1.0)
        case .blackboard:
            return CGColor(red: 0.095, green: 0.10, blue: 0.115, alpha: 1.0)
        }
    }
}

/// User preference for how the board backdrop theme is chosen when Whiteboard/Board mode turns on.
enum BoardThemePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case light = "whiteboard"
    case dark = "blackboard"

    var id: String { rawValue }

    init?(persistedValue: String) {
        switch persistedValue {
        case "system": self = .system
        case "whiteboard", "light": self = .light
        case "blackboard", "dark": self = .dark
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .system: return "Match System"
        case .light: return "Whiteboard (Light)"
        case .dark: return "Blackboard (Dark)"
        }
    }

    var shortTitle: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    func resolvedBoardMode(isSystemDark: Bool) -> BoardMode {
        switch self {
        case .system: return isSystemDark ? .blackboard : .whiteboard
        case .light: return .whiteboard
        case .dark: return .blackboard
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
        self.red = red.isFinite ? min(max(red, 0), 1) : 0
        self.green = green.isFinite ? min(max(green, 0), 1) : 0
        self.blue = blue.isFinite ? min(max(blue, 0), 1) : 0
        self.alpha = alpha.isFinite ? min(max(alpha, 0), 1) : 1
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

    /// Exact Tissue Box default light-background palette (`PenSettings.lightPresets`).
    static let defaultLightPalette: [BoardPaletteColor] = [
        BoardPaletteColor(name: "Ink Black", red: 0.05, green: 0.05, blue: 0.05),
        BoardPaletteColor(name: "Vermilion", red: 1.0, green: 0.1491, blue: 0.0),
        BoardPaletteColor(name: "Tangerine", red: 1.0, green: 0.4863, blue: 0.0),
        BoardPaletteColor(name: "Solar Gold", red: 1.0, green: 0.80, blue: 0.0),
        BoardPaletteColor(name: "Emerald", red: 0.1907, green: 0.9801, blue: 0.4746),
        BoardPaletteColor(name: "Cobalt", red: 0.2547, green: 0.5019, blue: 1.0),
        BoardPaletteColor(name: "Violet", red: 0.6716, green: 0.3365, blue: 1.0),
        BoardPaletteColor(name: "Ochre", red: 0.8439, green: 0.4791, blue: 0.0),
        BoardPaletteColor(name: "Teal", red: 0.0, green: 0.65, blue: 0.72)
    ]

    /// Exact Tissue Box default dark-background palette (`PenSettings.darkPresets`).
    static let defaultDarkPalette: [BoardPaletteColor] = [
        BoardPaletteColor(name: "Chalk White", red: 1.0, green: 1.0, blue: 1.0),
        BoardPaletteColor(name: "Coral Red", red: 1.0, green: 0.30, blue: 0.30),
        BoardPaletteColor(name: "Warm Orange", red: 1.0, green: 0.60, blue: 0.15),
        BoardPaletteColor(name: "Lemon", red: 1.0, green: 0.90, blue: 0.25),
        BoardPaletteColor(name: "Mint", red: 0.30, green: 1.0, blue: 0.45),
        BoardPaletteColor(name: "Sky Blue", red: 0.30, green: 0.60, blue: 1.0),
        BoardPaletteColor(name: "Lavender", red: 0.70, green: 0.40, blue: 1.0),
        BoardPaletteColor(name: "Rose Pink", red: 1.0, green: 0.40, blue: 0.70),
        BoardPaletteColor(name: "Cyan", red: 0.25, green: 0.85, blue: 0.92)
    ]

    static let defaultPalette: [BoardPaletteColor] = defaultLightPalette

    static func defaultPalette(for mode: BoardMode) -> [BoardPaletteColor] {
        mode == .blackboard ? defaultDarkPalette : defaultLightPalette
    }

    func matches(red r: Double, green g: Double, blue b: Double, tolerance: Double = 0.02) -> Bool {
        abs(red - r) <= tolerance && abs(green - g) <= tolerance && abs(blue - b) <= tolerance
    }

    func matches(_ cgColor: CGColor, tolerance: Double = 0.02) -> Bool {
        let fallback = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let ns = (NSColor(cgColor: cgColor) ?? fallback).usingColorSpace(.sRGB) ?? fallback
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        ns.getRed(&r, green: &g, blue: &b, alpha: &a)
        return matches(red: Double(r), green: Double(g), blue: Double(b), tolerance: tolerance)
    }

    /// Returns `true` if `cgColor` matches either the Light or Dark Tissue Box default preset at `presetIndex`.
    static func matchesDefaultPreset(_ cgColor: CGColor, at presetIndex: Int, tolerance: Double = 0.02) -> Bool {
        guard defaultLightPalette.indices.contains(presetIndex),
              defaultDarkPalette.indices.contains(presetIndex) else {
            return false
        }
        return defaultLightPalette[presetIndex].matches(cgColor, tolerance: tolerance)
            || defaultDarkPalette[presetIndex].matches(cgColor, tolerance: tolerance)
    }

    static func fromSwiftUIColor(_ color: Color, id: UUID = UUID(), name: String = "Custom") -> BoardPaletteColor {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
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
    case toggleAppEnabled
    case toggleOverlay
    case toggleKeystrokes
    case toggleCamera
    case cycleCameraPosition
    case toggleRecording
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
        case .toggleAppEnabled: return "Activate / Deactivate Tools (Global)"
        case .toggleOverlay: return "Toggle Overlay (Global)"
        case .toggleKeystrokes: return "Show Keystrokes (Global)"
        case .toggleCamera: return "Show Camera Overlay (Global)"
        case .cycleCameraPosition: return "Cycle Camera Corner (Global)"
        case .toggleRecording: return "Start / Stop Recording (Global)"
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
        case .quit: return "Quit DemoRig"
        }
    }

    var requiresModifier: Bool {
        switch self {
        case .toggleAppEnabled, .toggleOverlay, .toggleKeystrokes, .toggleCamera, .cycleCameraPosition, .toggleRecording, .openSettings, .quit:
            return true
        default:
            return false
        }
    }

    var defaultShortcut: KeyShortcut {
        switch self {
        case .toggleAppEnabled:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(controlKey | optionKey | cmdKey))
        case .toggleOverlay:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(cmdKey | shiftKey))
        case .toggleKeystrokes:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | shiftKey))
        case .toggleCamera:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: UInt32(cmdKey | shiftKey))
        case .cycleCameraPosition:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey | optionKey))
        case .toggleRecording:
            return KeyShortcut(keyCode: UInt32(kVK_ANSI_R), carbonModifiers: UInt32(cmdKey | shiftKey))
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
        case kVK_F1: return Self.functionKeyEquivalent(NSF1FunctionKey)
        case kVK_F2: return Self.functionKeyEquivalent(NSF2FunctionKey)
        case kVK_F3: return Self.functionKeyEquivalent(NSF3FunctionKey)
        case kVK_F4: return Self.functionKeyEquivalent(NSF4FunctionKey)
        case kVK_F5: return Self.functionKeyEquivalent(NSF5FunctionKey)
        case kVK_F6: return Self.functionKeyEquivalent(NSF6FunctionKey)
        case kVK_F7: return Self.functionKeyEquivalent(NSF7FunctionKey)
        case kVK_F8: return Self.functionKeyEquivalent(NSF8FunctionKey)
        case kVK_F9: return Self.functionKeyEquivalent(NSF9FunctionKey)
        case kVK_F10: return Self.functionKeyEquivalent(NSF10FunctionKey)
        case kVK_F11: return Self.functionKeyEquivalent(NSF11FunctionKey)
        case kVK_F12: return Self.functionKeyEquivalent(NSF12FunctionKey)
        case kVK_F13: return Self.functionKeyEquivalent(NSF13FunctionKey)
        case kVK_F14: return Self.functionKeyEquivalent(NSF14FunctionKey)
        case kVK_F15: return Self.functionKeyEquivalent(NSF15FunctionKey)
        case kVK_F16: return Self.functionKeyEquivalent(NSF16FunctionKey)
        case kVK_F17: return Self.functionKeyEquivalent(NSF17FunctionKey)
        case kVK_F18: return Self.functionKeyEquivalent(NSF18FunctionKey)
        case kVK_F19: return Self.functionKeyEquivalent(NSF19FunctionKey)
        case kVK_F20: return Self.functionKeyEquivalent(NSF20FunctionKey)
        default: return nil
        }
    }

    private static func functionKeyEquivalent(_ scalarValue: Int) -> KeyEquivalent? {
        guard let scalar = UnicodeScalar(scalarValue) else { return nil }
        return KeyEquivalent(Character(scalar))
    }

    static func isFunctionKey(_ keyCode: UInt32) -> Bool {
        switch Int(keyCode) {
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
             kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20:
            return true
        default:
            return false
        }
    }

    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        isFunctionKey(UInt32(keyCode))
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
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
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

enum FillOverlapMode: String, CaseIterable, Identifiable, Sendable {
    case replace
    case blend

    var id: String { rawValue }

    var title: String {
        switch self {
        case .replace: return "Replace"
        case .blend: return "Blend"
        }
    }
}

// MARK: - SessionState

@MainActor
@Observable
final class SessionState {
    static let focusRadiusRange: ClosedRange<CGFloat> = 40...500
    static let sharpieFadeDurationRange: ClosedRange<Double> = 0.35...3.0
    static let focusDimOpacityRange: ClosedRange<Double> = 0.20...0.90
    static let fillOpacityPresets: [Double] = [0.25, 0.50, 0.75, 1.0]
    nonisolated static let boardPatternSizeRange: ClosedRange<Double> = 16.0...80.0
    nonisolated static let defaultBoardPatternSize: Double = 30.0
    nonisolated static let strokeSmoothingRange: ClosedRange<Double> = 0.0...1.0
    nonisolated static let defaultStrokeSmoothing: Double = 0.50

    nonisolated static func clampedBoardPatternSize(_ value: Double) -> Double {
        guard value.isFinite else { return defaultBoardPatternSize }
        return min(max(value, boardPatternSizeRange.lowerBound), boardPatternSizeRange.upperBound)
    }

    nonisolated static func clampedStrokeSmoothing(_ value: Double) -> Double {
        guard value.isFinite else { return defaultStrokeSmoothing }
        return min(max(value, strokeSmoothingRange.lowerBound), strokeSmoothingRange.upperBound)
    }

    nonisolated static func strokeSmoothingDescriptor(for value: Double) -> String {
        let pct = Int((clampedStrokeSmoothing(value) * 100).rounded())
        if pct == 0 { return "Light" }
        if pct <= 35 { return "Natural" }
        if pct <= 65 { return "Smooth" }
        if pct <= 85 { return "Silky" }
        return "Ultra"
    }

    private enum DefaultsKey {
        static let penColor = "penColor"
        static let lightBoardPalette = "lightBoardPalette"
        static let darkBoardPalette = "darkBoardPalette"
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
        static let boardPatternSize = "boardPatternSize"
        static let boardWarmPaper = "boardWarmPaper"
        static let strokeSmoothing = "strokeSmoothing"
        static let whiteboardAutoSaveEnabled = "whiteboardAutoSaveEnabled"
        static let whiteboardSaveDirectoryPath = "whiteboardSaveDirectoryPath"
        static let globalHotkey = "globalHotkey"
        static let customShortcuts = "customShortcuts"
        static let migratedToggleAppEnabledFromF8 = "migratedToggleAppEnabledFromF8"
        static let excludedDisplayIDs = "excludedDisplayIDs"
        static let showKeystrokes = "showKeystrokes"
        static let keystrokeMaxCount = "keystrokeMaxCount"
        static let keystrokeDuration = "keystrokeDuration"
        static let keystrokePosition = "keystrokePosition"
        static let keystrokeIgnoredApps = "keystrokeIgnoredApps"
        static let keystrokeIgnoredShortcuts = "keystrokeIgnoredShortcuts"
        static let showCameraOverlay = "showCameraOverlay"
        static let selectedCameraIDs = "selectedCameraIDs"
        static let enabledCameraIDs = "enabledCameraIDs"
        static let selectedCameraID = "selectedCameraID"
        static let knownCameraNames = "knownCameraNames"
        static let cameraProfiles = "cameraProfiles"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let virtualDisplayPreset = "virtualDisplayPreset"
        static let virtualDisplayAutoMirror = "virtualDisplayAutoMirror"
        static let virtualDisplayAutoHideMenuBar = "virtualDisplayAutoHideMenuBar"
        static let virtualDisplayAutoHideDock = "virtualDisplayAutoHideDock"
        static let legacyRecordingAutoHideMenuBar = "recordingAutoHideMenuBar"
        static let legacyRecordingAutoHideDock = "recordingAutoHideDock"
        static let isAppEnabled = "isAppEnabled"
        static let savedSubControlState = "savedSubControlState"
        static let fillOpacity = "fillOpacity"
        static let fillGapTolerance = "fillGapTolerance"
        static let fillOverlapMode = "fillOverlapMode"
        static let recordingSaveDirectoryPath = "recordingSaveDirectoryPath"
        static let recordingFrameRate = "recordingFrameRate"
        static let recordingCodec = "recordingCodec"
        static let recordingFileFormat = "recordingFileFormat"
        static let recordingResolutionScale = "recordingResolutionScale"
        static let recordingColorProfile = "recordingColorProfile"
        static let recordingQuality = "recordingQuality"
        static let recording10BitHEVC = "recording10BitHEVC"
        static let recordingTargetDisplayID = "recordingTargetDisplayID"
        static let recordSystemAudio = "recordSystemAudio"
        static let recordMicrophone = "recordMicrophone"
        static let selectedMicrophoneID = "selectedMicrophoneID"
        static let recordingAutoBoostMicVolume = "recordingAutoBoostMicVolume"
        static let recordingMicrophoneVoiceIsolation = "recordingMicrophoneVoiceIsolation"
        static let recordingSeparateAudioTracks = "recordingSeparateAudioTracks"
        static let recordingShowCursor = "recordingShowCursor"
        static let recordingHideToolbar = "recordingHideToolbar"
        static let recordingRevealOnFinish = "recordingRevealOnFinish"
        static let recordingAutoEnable720pHiDPI = "recordingAutoEnable720pHiDPI"
        static let hasUsedScreenRecording = "hasUsedScreenRecording"
    }

    private static let jsonEncoder = JSONEncoder()
    private static let jsonDecoder = JSONDecoder()
    private static let persistenceDebounceDuration: Duration = .milliseconds(300)

    private static func clampFinite<T: BinaryFloatingPoint>(
        _ value: T,
        to range: ClosedRange<T>,
        fallback: T
    ) -> T {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private static func deduplicatedPreservingOrder(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let shouldDebouncePersistence: Bool
    @ObservationIgnored private var pendingWrites: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var pendingPersistenceTask: Task<Void, Never>?
    @ObservationIgnored private var isBatchUpdatingCamera = false
    @ObservationIgnored private var isResettingDefaults = false

    // Live overlay state
    var isOverlayVisible: Bool = false
    /// Floating toolbar stays hidden on activation by default; controlled via its own toggle / shortcut `T`.
    var isToolbarVisible: Bool = false
    var activeTool: AnnotationTool = .pen {
        didSet {
            guard activeTool != oldValue else { return }
            if activeTool != .focus {
                lastNonFocusTool = activeTool
            }
        }
    }
    private(set) var lastNonFocusTool: AnnotationTool = .pen
    var boardMode: BoardMode = .transparent {
        didSet {
            guard boardMode != oldValue else { return }
            if boardMode != .transparent {
                let maxIdx = max(0, palette(for: boardMode).count - 1)
                if selectedBoardPaletteIndex > maxIdx {
                    selectedBoardPaletteIndex = maxIdx
                }
            }
        }
    }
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
            guard penColor != oldValue else { return }
            persist(penColor.rawValue, forKey: DefaultsKey.penColor)
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    /// Separate customizable pen/fill color palette for Whiteboard (Light) background.
    var lightBoardPalette: [BoardPaletteColor] {
        didSet {
            if lightBoardPalette.isEmpty {
                lightBoardPalette = BoardPaletteColor.defaultLightPalette
                return
            }
            guard lightBoardPalette != oldValue else { return }
            let maxLightClamp = (boardMode == .transparent)
                ? max(lightBoardPalette.count, darkBoardPalette.count)
                : lightBoardPalette.count
            if boardMode != .blackboard && selectedBoardPaletteIndex >= maxLightClamp {
                selectedBoardPaletteIndex = max(0, maxLightClamp - 1)
            }
            let snapshot = lightBoardPalette
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.lightBoardPalette) {
                if let data = try? Self.jsonEncoder.encode(snapshot) {
                    defaults.set(data, forKey: DefaultsKey.lightBoardPalette)
                }
            }
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    /// Separate customizable pen/fill color palette for Blackboard (Dark) background.
    var darkBoardPalette: [BoardPaletteColor] {
        didSet {
            if darkBoardPalette.isEmpty {
                darkBoardPalette = BoardPaletteColor.defaultDarkPalette
                return
            }
            guard darkBoardPalette != oldValue else { return }
            let maxDarkClamp = (boardMode == .transparent)
                ? max(lightBoardPalette.count, darkBoardPalette.count)
                : darkBoardPalette.count
            if boardMode != .whiteboard && selectedBoardPaletteIndex >= maxDarkClamp {
                selectedBoardPaletteIndex = max(0, maxDarkClamp - 1)
            }
            let snapshot = darkBoardPalette
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.darkBoardPalette) {
                if let data = try? Self.jsonEncoder.encode(snapshot) {
                    defaults.set(data, forKey: DefaultsKey.darkBoardPalette)
                }
            }
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    /// Active board color palette for the current board backdrop (Light for Whiteboard, Dark for Blackboard).
    var boardPalette: [BoardPaletteColor] {
        get {
            boardMode == .blackboard ? darkBoardPalette : lightBoardPalette
        }
        set {
            if boardMode == .blackboard {
                darkBoardPalette = newValue
            } else {
                lightBoardPalette = newValue
            }
        }
    }

    func palette(for mode: BoardMode) -> [BoardPaletteColor] {
        mode == .blackboard ? darkBoardPalette : lightBoardPalette
    }

    var selectedBoardPaletteIndex: Int {
        didSet {
            let maxPaletteCount = (boardMode == .transparent)
                ? max(lightBoardPalette.count, darkBoardPalette.count)
                : palette(for: boardMode).count
            let clamped = min(max(selectedBoardPaletteIndex, 0), max(0, maxPaletteCount - 1))
            if clamped != selectedBoardPaletteIndex { selectedBoardPaletteIndex = clamped; return }
            guard selectedBoardPaletteIndex != oldValue else { return }
            persist(selectedBoardPaletteIndex, forKey: DefaultsKey.selectedBoardPaletteIndex)
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    var activeBoardPenColor: BoardPaletteColor {
        let activePalette = boardPalette
        let idx = min(max(selectedBoardPaletteIndex, 0), max(0, activePalette.count - 1))
        return activePalette.indices.contains(idx)
            ? activePalette[idx]
            : BoardPaletteColor.defaultPalette(for: boardMode)[0]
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

    var activeSharpieNSColor: NSColor {
        boardMode == .transparent ? sharpieColor.nsColor : activeBoardPenColor.nsColor
    }

    var activeSharpieCGColor: CGColor {
        activeSharpieNSColor.cgColor
    }

    var activeSharpieSwiftUIColor: Color {
        boardMode == .transparent ? sharpieColor.swiftUIColor : activeBoardPenColor.swiftUIColor
    }

    var penWidth: PenWidth {
        didSet {
            guard penWidth != oldValue else { return }
            persist(penWidth.rawValue, forKey: DefaultsKey.penWidth)
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    /// Fill opacity for the Flood Fill tool (0.15...1.0; cycles 25% / 50% / 75% / 100% from the toolbar).
    var fillOpacity: Double {
        didSet {
            guard fillOpacity != oldValue else { return }
            let fallback = oldValue.isFinite ? Self.clampFinite(oldValue, to: 0.15...1.0, fallback: 0.25) : 0.25
            let clamped = Self.clampFinite(fillOpacity, to: 0.15...1.0, fallback: fallback)
            if clamped != fillOpacity { fillOpacity = clamped; return }
            let value = fillOpacity
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.fillOpacity) {
                defaults.set(value, forKey: DefaultsKey.fillOpacity)
            }
        }
    }

    /// Gap closing tolerance in points for Flood Fill: Strict (0), Auto (2.5), Wide (5.0).
    var fillGapTolerance: CGFloat {
        didSet {
            guard fillGapTolerance != oldValue else { return }
            let fallback = oldValue.isFinite ? Self.clampFinite(oldValue, to: 0...8.0, fallback: 2.5) : 2.5
            let clamped = Self.clampFinite(fillGapTolerance, to: 0...8.0, fallback: fallback)
            if clamped != fillGapTolerance { fillGapTolerance = clamped; return }
            persist(Double(fillGapTolerance), forKey: DefaultsKey.fillGapTolerance)
        }
    }

    /// Whether refilling an already-filled region replaces the existing fill or blends on top of it.
    var fillOverlapMode: FillOverlapMode {
        didSet {
            guard fillOverlapMode != oldValue else { return }
            persist(fillOverlapMode.rawValue, forKey: DefaultsKey.fillOverlapMode)
        }
    }

    var sharpieColor: SharpieColor {
        didSet {
            guard sharpieColor != oldValue else { return }
            persist(sharpieColor.rawValue, forKey: DefaultsKey.sharpieColor)
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    /// When true, Sharpie strokes stay on canvas until erased or cleared; when false, they fade out after `sharpieFadeDuration`.
    var sharpiePersistent: Bool {
        didSet {
            guard sharpiePersistent != oldValue else { return }
            persist(sharpiePersistent, forKey: DefaultsKey.sharpiePersistent)
        }
    }

    var sharpieFadeDuration: Double {
        didSet {
            guard sharpieFadeDuration != oldValue else { return }
            let fallback = oldValue.isFinite ? Self.clampFinite(oldValue, to: Self.sharpieFadeDurationRange, fallback: 1.0) : 1.0
            let clamped = Self.clampFinite(sharpieFadeDuration, to: Self.sharpieFadeDurationRange, fallback: fallback)
            if clamped != sharpieFadeDuration { sharpieFadeDuration = clamped; return }
            let value = sharpieFadeDuration
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.sharpieFadeDuration) {
                defaults.set(value, forKey: DefaultsKey.sharpieFadeDuration)
            }
            if !isResettingDefaults {
                onVisualConfigChanged?()
            }
        }
    }

    var focusRadius: CGFloat {
        didSet {
            guard focusRadius != oldValue else { return }
            let fallback = oldValue.isFinite ? Self.clampFinite(oldValue, to: Self.focusRadiusRange, fallback: 135) : 135
            let clamped = Self.clampFinite(focusRadius, to: Self.focusRadiusRange, fallback: fallback)
            if clamped != focusRadius { focusRadius = clamped; return }
            let value = Double(focusRadius)
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.focusRadius) {
                defaults.set(value, forKey: DefaultsKey.focusRadius)
            }
            if !isResettingDefaults {
                (onFocusConfigChanged ?? onVisualConfigChanged)?()
            }
        }
    }

    var focusDimOpacity: Double {
        didSet {
            guard focusDimOpacity != oldValue else { return }
            let fallback = oldValue.isFinite ? Self.clampFinite(oldValue, to: Self.focusDimOpacityRange, fallback: 0.62) : 0.62
            let clamped = Self.clampFinite(focusDimOpacity, to: Self.focusDimOpacityRange, fallback: fallback)
            if clamped != focusDimOpacity { focusDimOpacity = clamped; return }
            let value = focusDimOpacity
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.focusDimOpacity) {
                defaults.set(value, forKey: DefaultsKey.focusDimOpacity)
            }
            if !isResettingDefaults {
                (onFocusConfigChanged ?? onVisualConfigChanged)?()
            }
        }
    }

    var autoClearOnHide: Bool {
        didSet { persist(autoClearOnHide, forKey: DefaultsKey.autoClearOnHide) }
    }

    var virtualDisplayPreset: VirtualDisplayPreset {
        didSet { persist(virtualDisplayPreset.rawValue, forKey: DefaultsKey.virtualDisplayPreset) }
    }

    var virtualDisplayAutoMirror: Bool {
        didSet { persist(virtualDisplayAutoMirror, forKey: DefaultsKey.virtualDisplayAutoMirror) }
    }

    /// Automatically enables macOS menu bar auto-hide while the Virtual Screen is active and restores the prior state on deactivation.
    var virtualDisplayAutoHideMenuBar: Bool {
        didSet { persist(virtualDisplayAutoHideMenuBar, forKey: DefaultsKey.virtualDisplayAutoHideMenuBar) }
    }

    /// Automatically enables macOS Dock auto-hide while the Virtual Screen is active and restores the prior state on deactivation.
    var virtualDisplayAutoHideDock: Bool {
        didSet { persist(virtualDisplayAutoHideDock, forKey: DefaultsKey.virtualDisplayAutoHideDock) }
    }

    /// When enabled, canvas drawing strictly accepts stylus/Apple Pencil (`.tabletPoint`) input
    /// and ignores non-stylus mouse/trackpad clicks.
    var pencilOnlyMode: Bool {
        didSet {
            persist(pencilOnlyMode, forKey: DefaultsKey.pencilOnlyMode)
            if !isResettingDefaults {
                DiagnosticLogger.shared.log("state", "pencilOnlyMode", details: "enabled=\(self.pencilOnlyMode)")
            }
        }
    }

    /// Opt-in diagnostic logging for troubleshooting Sidecar/iPad touch, stylus, focus, and overlay issues.
    var diagnosticLoggingEnabled: Bool {
        didSet {
            persist(diagnosticLoggingEnabled, forKey: DefaultsKey.diagnosticLoggingEnabled)
            if !isResettingDefaults {
                onDiagnosticLoggingChanged?(diagnosticLoggingEnabled)
            }
        }
    }

    /// Persisted board theme preference (`Match System`, `Light`, or `Dark`) used when Board Mode turns on.
    var boardThemePreference: BoardThemePreference {
        didSet {
            guard boardThemePreference != oldValue else { return }
            persist(boardThemePreference.rawValue, forKey: DefaultsKey.defaultBoardStyle)
            if !isResettingDefaults && boardMode != .transparent {
                setBoardMode(preferredBoardStyle, ensureVisible: false, updatePreference: false)
            }
        }
    }

    /// Snapshot of whether macOS is currently in Dark Mode (updated live when `effectiveAppearance` changes).
    private(set) var isSystemDarkMode: Bool

    /// Resolved concrete board backdrop (`Whiteboard` or `Blackboard`) taking `boardThemePreference` and macOS appearance into account.
    var preferredBoardStyle: BoardMode {
        get {
            boardThemePreference.resolvedBoardMode(isSystemDark: isSystemDarkMode)
        }
        set {
            boardThemePreference = (newValue == .blackboard) ? .dark : .light
        }
    }

    /// Background pattern rendered on Whiteboard / Blackboard (Dots, Grid, Ruled, or None).
    var boardPattern: BoardPattern {
        didSet {
            guard boardPattern != oldValue else { return }
            persist(boardPattern.rawValue, forKey: DefaultsKey.boardPattern)
            if !isResettingDefaults {
                onToolOrBoardChanged?()
            }
        }
    }

    var boardPatternSize: Double {
        didSet {
            guard boardPatternSize != oldValue else { return }
            let clamped = Self.clampedBoardPatternSize(boardPatternSize)
            if clamped != boardPatternSize { boardPatternSize = clamped; return }
            let value = boardPatternSize
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.boardPatternSize) {
                defaults.set(value, forKey: DefaultsKey.boardPatternSize)
            }
            if !isResettingDefaults {
                onToolOrBoardChanged?()
            }
        }
    }

    var boardWarmPaper: Bool {
        didSet {
            guard boardWarmPaper != oldValue else { return }
            persist(boardWarmPaper, forKey: DefaultsKey.boardWarmPaper)
            if !isResettingDefaults {
                onToolOrBoardChanged?()
            }
        }
    }

    var strokeSmoothing: Double {
        didSet {
            guard strokeSmoothing != oldValue else { return }
            let clamped = Self.clampedStrokeSmoothing(strokeSmoothing)
            if clamped != strokeSmoothing { strokeSmoothing = clamped; return }
            let value = strokeSmoothing
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.strokeSmoothing) {
                defaults.set(value, forKey: DefaultsKey.strokeSmoothing)
            }
        }
    }

    /// Automatically saves each whiteboard session as a Tissue Box `.wb` file into `whiteboardSaveDirectoryPath`.
    var whiteboardAutoSaveEnabled: Bool {
        didSet {
            persist(whiteboardAutoSaveEnabled, forKey: DefaultsKey.whiteboardAutoSaveEnabled)
        }
    }

    /// Dedicated directory where `.wb` whiteboard sessions are auto-saved (empty = default `~/Movies/DemoRig/whiteboards`).
    var whiteboardSaveDirectoryPath: String {
        didSet {
            persist(whiteboardSaveDirectoryPath, forKey: DefaultsKey.whiteboardSaveDirectoryPath)
        }
    }

    static var defaultWhiteboardSaveDirectoryURL: URL {
        RecordingFileNaming.defaultWhiteboardsDirectoryURL()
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
            guard excludedDisplayIDs != oldValue else { return }
            persist(Array(excludedDisplayIDs), forKey: DefaultsKey.excludedDisplayIDs)
            if !isResettingDefaults {
                onDisplaySelectionChanged?()
            }
        }
    }

    /// Persistent set of display UUIDs locked to Apple Pencil / stylus input only (e.g., Sidecar iPad).
    var pencilOnlyDisplayIDs: Set<String> {
        didSet {
            guard pencilOnlyDisplayIDs != oldValue else { return }
            persist(Array(pencilOnlyDisplayIDs), forKey: DefaultsKey.pencilOnlyDisplayIDs)
            if !isResettingDefaults {
                DiagnosticLogger.shared.log("state", "pencilOnlyDisplays", details: "count=\(self.pencilOnlyDisplayIDs.count)")
            }
        }
    }

    /// Independently toggleable KeyCastr-style keystroke HUD (works even when drawing overlay is hidden).
    var showKeystrokes: Bool {
        didSet {
            persist(showKeystrokes, forKey: DefaultsKey.showKeystrokes)
            if !isResettingDefaults {
                onKeystrokesConfigChanged?()
            }
        }
    }

    var keystrokeMaxCount: Int {
        didSet {
            let clamped = min(max(keystrokeMaxCount, 1), 10)
            if clamped != keystrokeMaxCount { keystrokeMaxCount = clamped; return }
            guard keystrokeMaxCount != oldValue else { return }
            persist(keystrokeMaxCount, forKey: DefaultsKey.keystrokeMaxCount)
            if !isResettingDefaults {
                onKeystrokesConfigChanged?()
            }
        }
    }

    var keystrokeDuration: Double {
        didSet {
            guard keystrokeDuration != oldValue else { return }
            let fallback = oldValue.isFinite ? Self.clampFinite(oldValue, to: 0.5...5.0, fallback: 1.8) : 1.8
            let clamped = Self.clampFinite(keystrokeDuration, to: 0.5...5.0, fallback: fallback)
            if clamped != keystrokeDuration { keystrokeDuration = clamped; return }
            let value = keystrokeDuration
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.keystrokeDuration) {
                defaults.set(value, forKey: DefaultsKey.keystrokeDuration)
            }
            // KeystrokeOverlay reads `state.keystrokeDuration` dynamically on each keystroke,
            // so avoid re-running `syncKeystrokes(promptIfNeeded: true)` on every slider tick.
        }
    }

    var keystrokePosition: KeystrokePosition {
        didSet {
            guard keystrokePosition != oldValue else { return }
            persist(keystrokePosition.rawValue, forKey: DefaultsKey.keystrokePosition)
            if !isResettingDefaults {
                onKeystrokesConfigChanged?()
            }
        }
    }

    /// Applications whose keystrokes are never displayed by the Keystroke HUD.
    var keystrokeIgnoredApps: [IgnoredKeystrokeApp] {
        didSet {
            guard keystrokeIgnoredApps != oldValue else { return }
            ignoredKeystrokeBundleIDs = Set(keystrokeIgnoredApps.map(\.bundleIdentifier))
            persistEncoded(keystrokeIgnoredApps, forKey: DefaultsKey.keystrokeIgnoredApps)
            if !isResettingDefaults {
                onKeystrokesConfigChanged?()
            }
        }
    }

    private(set) var ignoredKeystrokeBundleIDs: Set<String>

    /// Individual keys or modifier combinations that are never displayed by the Keystroke HUD.
    var keystrokeIgnoredShortcuts: [KeyShortcut] {
        didSet {
            guard keystrokeIgnoredShortcuts != oldValue else { return }
            ignoredKeystrokeShortcuts = Set(keystrokeIgnoredShortcuts)
            persistEncoded(keystrokeIgnoredShortcuts, forKey: DefaultsKey.keystrokeIgnoredShortcuts)
            if !isResettingDefaults {
                onKeystrokesConfigChanged?()
            }
        }
    }

    private(set) var ignoredKeystrokeShortcuts: Set<KeyShortcut>

    // MARK: - Camera Overlay Preferences

    /// Master toggle for floating camera overlays (draws above annotations).
    var showCameraOverlay: Bool {
        didSet {
            guard showCameraOverlay != oldValue else { return }
            persist(showCameraOverlay, forKey: DefaultsKey.showCameraOverlay)
            if !isResettingDefaults {
                onCameraConfigChanged?()
            }
        }
    }

    /// Ordered list of explicitly selected/connected camera `AVCaptureDevice.uniqueID`s.
    /// Only cameras in this list are allowed to connect to `AVCaptureSession`, appear in the menu bar
    /// Cameras submenu, or receive dedicated configuration tabs in Settings.
    var selectedCameraIDs: [String] {
        didSet {
            let deduped = Self.deduplicatedPreservingOrder(selectedCameraIDs)
            if deduped != selectedCameraIDs {
                selectedCameraIDs = deduped
                return
            }
            guard selectedCameraIDs != oldValue else { return }
            persist(selectedCameraIDs, forKey: DefaultsKey.selectedCameraIDs)
            let allowedSet = Set(selectedCameraIDs)
            let filteredEnabled = enabledCameraIDs.filter { allowedSet.contains($0) }
            if filteredEnabled != enabledCameraIDs {
                enabledCameraIDs = filteredEnabled
            }
            if !isBatchUpdatingCamera && !isResettingDefaults {
                onCameraConfigChanged?()
            }
        }
    }

    /// Ordered list of enabled (currently shown) camera `AVCaptureDevice.uniqueID`s (always a subset of `selectedCameraIDs`).
    var enabledCameraIDs: [String] {
        didSet {
            let deduped = Self.deduplicatedPreservingOrder(enabledCameraIDs)
            if deduped != enabledCameraIDs {
                enabledCameraIDs = deduped
                return
            }
            guard enabledCameraIDs != oldValue else { return }
            persist(enabledCameraIDs, forKey: DefaultsKey.enabledCameraIDs)
            if !isBatchUpdatingCamera && !isResettingDefaults {
                onCameraConfigChanged?()
            }
        }
    }

    /// Last observed friendly display names for explicitly selected cameras so disconnected USB/Continuity
    /// devices retain readable names and configuration tabs while unplugged.
    var knownCameraNames: [String: String] {
        didSet {
            guard knownCameraNames != oldValue else { return }
            persist(knownCameraNames, forKey: DefaultsKey.knownCameraNames)
        }
    }

    /// Camera ID currently selected for configuration in Settings → Camera.
    var editingCameraID: String {
        didSet {
            guard editingCameraID != oldValue else { return }
            persist(editingCameraID, forKey: DefaultsKey.selectedCameraID)
        }
    }

    /// Per-camera profiles (aspect ratio, shape, edge style, size, mirror, zoom, position, hover) keyed by camera `uniqueID`.
    var cameraProfiles: [String: CameraDeviceProfile] {
        didSet {
            guard cameraProfiles != oldValue else { return }
            let snapshot = cameraProfiles
            let defaults = self.defaults
            scheduleDebouncedWrite(forKey: DefaultsKey.cameraProfiles) {
                if let data = try? Self.jsonEncoder.encode(snapshot) {
                    defaults.set(data, forKey: DefaultsKey.cameraProfiles)
                }
            }
            if !isBatchUpdatingCamera && !isResettingDefaults {
                (onCameraAppearanceChanged ?? onCameraConfigChanged)?()
            }
        }
    }

    // MARK: - Screen Recording Preferences

    /// Directory where screen recordings are saved (empty = default `~/Movies/DemoRig/screen recordings`).
    var recordingSaveDirectoryPath: String {
        didSet {
            persist(recordingSaveDirectoryPath, forKey: DefaultsKey.recordingSaveDirectoryPath)
        }
    }

    var resolvedRecordingSaveDirectoryURL: URL {
        let trimmed = recordingSaveDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return RecordingFileNaming.defaultDirectoryURL()
        }
        return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
    }

    var recordingFrameRate: RecordingFrameRate {
        didSet {
            persist(recordingFrameRate.rawValue, forKey: DefaultsKey.recordingFrameRate)
        }
    }

    var recordingCodec: RecordingCodec {
        didSet {
            persist(recordingCodec.rawValue, forKey: DefaultsKey.recordingCodec)
        }
    }

    var recordingFileFormat: RecordingFileFormat {
        didSet {
            persist(recordingFileFormat.rawValue, forKey: DefaultsKey.recordingFileFormat)
        }
    }

    var recordingResolutionScale: RecordingResolutionScale {
        didSet {
            persist(recordingResolutionScale.rawValue, forKey: DefaultsKey.recordingResolutionScale)
        }
    }

    var recordingColorProfile: RecordingColorProfile {
        didSet {
            persist(recordingColorProfile.rawValue, forKey: DefaultsKey.recordingColorProfile)
        }
    }

    var recordingQuality: RecordingQuality {
        didSet {
            persist(recordingQuality.rawValue, forKey: DefaultsKey.recordingQuality)
        }
    }

    /// Enables 10-bit HEVC Main10 (`l10r` capture) when HEVC codec is active for richer colors and zero gradient banding.
    var recording10BitHEVC: Bool {
        didSet {
            persist(recording10BitHEVC, forKey: DefaultsKey.recording10BitHEVC)
        }
    }

    /// Persistent display UUID to record, or empty string for Auto (prefers active Virtual Screen, else cursor/main display).
    var recordingTargetDisplayID: String {
        didSet {
            persist(recordingTargetDisplayID, forKey: DefaultsKey.recordingTargetDisplayID)
        }
    }

    var recordSystemAudio: Bool {
        didSet {
            persist(recordSystemAudio, forKey: DefaultsKey.recordSystemAudio)
        }
    }

    var recordMicrophone: Bool {
        didSet {
            persist(recordMicrophone, forKey: DefaultsKey.recordMicrophone)
        }
    }

    /// `AVCaptureDevice.uniqueID` of selected microphone, or empty string for System Default.
    var selectedMicrophoneID: String {
        didSet {
            persist(selectedMicrophoneID, forKey: DefaultsKey.selectedMicrophoneID)
        }
    }

    /// Automatically unmutes and raises the selected microphone input volume to high (100%) before recording starts.
    /// Tracks whether the user has previously used or granted Screen Recording so post-update ad-hoc
    /// permission re-registration only prompts recording users (never annotation-only users).
    var hasUsedScreenRecording: Bool {
        didSet {
            persist(hasUsedScreenRecording, forKey: DefaultsKey.hasUsedScreenRecording)
        }
    }

    var recordingAutoBoostMicVolume: Bool {
        didSet {
            persist(recordingAutoBoostMicVolume, forKey: DefaultsKey.recordingAutoBoostMicVolume)
        }
    }

    /// Applies Apple's `AUSoundIsolation` (High Quality Voice) to the recorded microphone track
    /// unless macOS Control Center Voice Isolation is already active on the audio route.
    var recordingMicrophoneVoiceIsolation: Bool {
        didSet {
            persist(recordingMicrophoneVoiceIsolation, forKey: DefaultsKey.recordingMicrophoneVoiceIsolation)
        }
    }

    /// When `false` (default), System Audio and Microphone are mixed in real time into one stereo AAC track
    /// so VLC, web browsers, YouTube, and QuickTime all play complete audio automatically.
    /// When `true`, System Audio and Microphone are written as two separate audio tracks for NLE editors.
    var recordingSeparateAudioTracks: Bool {
        didSet {
            persist(recordingSeparateAudioTracks, forKey: DefaultsKey.recordingSeparateAudioTracks)
        }
    }

    var recordingShowCursor: Bool {
        didSet {
            persist(recordingShowCursor, forKey: DefaultsKey.recordingShowCursor)
        }
    }

    var recordingHideToolbar: Bool {
        didSet {
            persist(recordingHideToolbar, forKey: DefaultsKey.recordingHideToolbar)
        }
    }

    var recordingRevealOnFinish: Bool {
        didSet {
            persist(recordingRevealOnFinish, forKey: DefaultsKey.recordingRevealOnFinish)
        }
    }

    /// When enabled, starting a recording automatically turns on the 720p HiDPI (2560 × 1440 / 2K backing) Virtual Screen
    /// and disables it again when recording stops (if it was not already active).
    var recordingAutoEnable720pHiDPI: Bool {
        didSet {
            persist(recordingAutoEnable720pHiDPI, forKey: DefaultsKey.recordingAutoEnable720pHiDPI)
        }
    }

    /// Master power switch for DemoRig. When disabled, all sub-controls (annotations, keystrokes,
    /// camera overlays, virtual display) and global hotkeys are suspended, and their last active state is
    /// restored when re-enabled.
    var isAppEnabled: Bool {
        didSet {
            persist(isAppEnabled, forKey: DefaultsKey.isAppEnabled)
            if !isResettingDefaults {
                onAppEnabledChanged?(isAppEnabled)
            }
        }
    }

    /// Snapshot of which sub-controls were active before DemoRig was disabled.
    var savedSubControlState: SavedSubControlState {
        didSet {
            guard savedSubControlState != oldValue else { return }
            persistEncoded(savedSubControlState, forKey: DefaultsKey.savedSubControlState)
        }
    }

    /// Persisted flag tracking whether first-install permission onboarding has completed.
    var hasCompletedOnboarding: Bool {
        didSet {
            guard hasCompletedOnboarding != oldValue else { return }
            persist(hasCompletedOnboarding, forKey: DefaultsKey.hasCompletedOnboarding)
        }
    }

    /// Persisted configurable keyboard shortcuts keyed by action.
    var shortcuts: [ShortcutAction: KeyShortcut] {
        didSet {
            guard shortcuts != oldValue else { return }
            guard !isResettingDefaults else { return }
            let encodedMap = Dictionary(uniqueKeysWithValues: shortcuts.map { ($0.key.rawValue, $0.value) })
            persistEncoded(encodedMap, forKey: DefaultsKey.customShortcuts)
            notifyChangedGlobalHotkeys(from: oldValue, to: shortcuts)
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
                // Non-fatal in unsigned/local debug builds; record for troubleshooting.
                DiagnosticLogger.shared.log(
                    "state",
                    "launchAtLoginError",
                    details: "target=\(newValue) error=\"\(error.localizedDescription)\""
                )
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
    @ObservationIgnored var onFocusConfigChanged: (() -> Void)?
    @ObservationIgnored var onAppEnabledHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onKeystrokesHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onCameraHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onCameraCyclePositionHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onRecordingHotkeyChanged: ((HotkeyShortcut) -> Void)?
    @ObservationIgnored var onSuspendGlobalHotkeys: ((Bool) -> Void)?
    @ObservationIgnored var onToggleAppEnabled: (() -> Void)?
    @ObservationIgnored var onToggleRecording: (() -> Void)?
    @ObservationIgnored var onDisplaySelectionChanged: (() -> Void)?
    @ObservationIgnored var onKeystrokesConfigChanged: (() -> Void)?
    @ObservationIgnored var onCameraConfigChanged: (() -> Void)?
    @ObservationIgnored var onCameraAppearanceChanged: (() -> Void)?
    @ObservationIgnored var onCameraPositionChanged: ((String?, Bool) -> Void)?
    @ObservationIgnored var onAppEnabledChanged: ((Bool) -> Void)?
    @ObservationIgnored var onDiagnosticLoggingChanged: ((Bool) -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?
    @ObservationIgnored private let systemDarkModeProvider: @MainActor () -> Bool

    static func detectSystemDarkMode() -> Bool {
        if let app = NSApp {
            return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle")?.caseInsensitiveCompare("Dark") == .orderedSame
    }

    init(
        defaults: UserDefaults = .standard,
        debouncePersistence: Bool? = nil,
        systemDarkModeProvider: (@MainActor () -> Bool)? = nil
    ) {
        self.defaults = defaults
        self.shouldDebouncePersistence = debouncePersistence ?? (defaults === UserDefaults.standard)
        let darkProvider = systemDarkModeProvider ?? { SessionState.detectSystemDarkMode() }
        self.systemDarkModeProvider = darkProvider
        self.isSystemDarkMode = darkProvider()
        self.penColor = defaults.string(forKey: DefaultsKey.penColor).flatMap(PenColor.init(rawValue:)) ?? .red
        let loadedLightPalette: [BoardPaletteColor]
        if let paletteData = defaults.data(forKey: DefaultsKey.lightBoardPalette),
           let decodedPalette = try? Self.jsonDecoder.decode([BoardPaletteColor].self, from: paletteData),
           !decodedPalette.isEmpty {
            loadedLightPalette = decodedPalette
        } else {
            loadedLightPalette = BoardPaletteColor.defaultLightPalette
        }
        self.lightBoardPalette = loadedLightPalette

        let loadedDarkPalette: [BoardPaletteColor]
        if let paletteData = defaults.data(forKey: DefaultsKey.darkBoardPalette),
           let decodedPalette = try? Self.jsonDecoder.decode([BoardPaletteColor].self, from: paletteData),
           !decodedPalette.isEmpty {
            loadedDarkPalette = decodedPalette
        } else {
            loadedDarkPalette = BoardPaletteColor.defaultDarkPalette
        }
        self.darkBoardPalette = loadedDarkPalette

        let savedPaletteIdx = defaults.integer(forKey: DefaultsKey.selectedBoardPaletteIndex)
        let maxLoadedPaletteCount = max(loadedLightPalette.count, loadedDarkPalette.count)
        self.selectedBoardPaletteIndex = min(max(savedPaletteIdx, 0), max(0, maxLoadedPaletteCount - 1))
        self.penWidth = defaults.string(forKey: DefaultsKey.penWidth).flatMap(PenWidth.init(rawValue:)) ?? .medium
        let savedFillOpacity = defaults.double(forKey: DefaultsKey.fillOpacity)
        self.fillOpacity = (savedFillOpacity.isFinite && savedFillOpacity > 0)
            ? Self.clampFinite(savedFillOpacity, to: 0.15...1.0, fallback: 0.25)
            : 0.25
        if defaults.object(forKey: DefaultsKey.fillGapTolerance) != nil {
            let savedGap = defaults.double(forKey: DefaultsKey.fillGapTolerance)
            self.fillGapTolerance = CGFloat(Self.clampFinite(savedGap, to: 0...8.0, fallback: 2.5))
        } else {
            self.fillGapTolerance = 2.5
        }
        self.fillOverlapMode = defaults.string(forKey: DefaultsKey.fillOverlapMode).flatMap(FillOverlapMode.init(rawValue:)) ?? .replace
        self.sharpieColor = defaults.string(forKey: DefaultsKey.sharpieColor).flatMap(SharpieColor.init(rawValue:)) ?? .red

        if defaults.object(forKey: DefaultsKey.sharpiePersistent) != nil {
            self.sharpiePersistent = defaults.bool(forKey: DefaultsKey.sharpiePersistent)
        } else {
            self.sharpiePersistent = true
        }

        let savedFade = defaults.double(forKey: DefaultsKey.sharpieFadeDuration)
        self.sharpieFadeDuration = (savedFade.isFinite && savedFade > 0)
            ? Self.clampFinite(savedFade, to: Self.sharpieFadeDurationRange, fallback: 1.0)
            : 1.0

        let savedRadius = defaults.double(forKey: DefaultsKey.focusRadius)
        self.focusRadius = (savedRadius.isFinite && savedRadius > 0)
            ? Self.clampFinite(CGFloat(savedRadius), to: Self.focusRadiusRange, fallback: 135)
            : 135

        let savedDim = defaults.double(forKey: DefaultsKey.focusDimOpacity)
        self.focusDimOpacity = (savedDim.isFinite && savedDim > 0)
            ? Self.clampFinite(savedDim, to: Self.focusDimOpacityRange, fallback: 0.62)
            : 0.62
        self.autoClearOnHide = defaults.bool(forKey: DefaultsKey.autoClearOnHide)
        self.pencilOnlyMode = defaults.bool(forKey: DefaultsKey.pencilOnlyMode)
        self.diagnosticLoggingEnabled = defaults.bool(forKey: DefaultsKey.diagnosticLoggingEnabled)
        let savedBoard = defaults.string(forKey: DefaultsKey.defaultBoardStyle).flatMap(BoardThemePreference.init(persistedValue:))
        self.boardThemePreference = savedBoard ?? .system
        self.boardPattern = defaults.string(forKey: DefaultsKey.boardPattern).flatMap(BoardPattern.init(rawValue:)) ?? .dots
        if defaults.object(forKey: DefaultsKey.boardPatternSize) != nil {
            self.boardPatternSize = Self.clampedBoardPatternSize(defaults.double(forKey: DefaultsKey.boardPatternSize))
        } else {
            self.boardPatternSize = Self.defaultBoardPatternSize
        }
        self.boardWarmPaper = defaults.bool(forKey: DefaultsKey.boardWarmPaper)
        if defaults.object(forKey: DefaultsKey.strokeSmoothing) != nil {
            self.strokeSmoothing = Self.clampedStrokeSmoothing(defaults.double(forKey: DefaultsKey.strokeSmoothing))
        } else {
            self.strokeSmoothing = Self.defaultStrokeSmoothing
        }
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
        self.keystrokeDuration = (savedDuration.isFinite && savedDuration > 0)
            ? Self.clampFinite(savedDuration, to: 0.5...5.0, fallback: 1.8)
            : 1.8
        self.keystrokePosition = defaults.string(forKey: DefaultsKey.keystrokePosition).flatMap(KeystrokePosition.init(rawValue:)) ?? .bottomCenter
        let loadedIgnoredApps: [IgnoredKeystrokeApp]
        if let ignoredData = defaults.data(forKey: DefaultsKey.keystrokeIgnoredApps),
           let decodedIgnored = try? Self.jsonDecoder.decode([IgnoredKeystrokeApp].self, from: ignoredData) {
            loadedIgnoredApps = decodedIgnored
        } else {
            loadedIgnoredApps = []
        }
        self.keystrokeIgnoredApps = loadedIgnoredApps
        self.ignoredKeystrokeBundleIDs = Set(loadedIgnoredApps.map(\.bundleIdentifier))

        let loadedIgnoredShortcuts: [KeyShortcut]
        if let ignoredKeysData = defaults.data(forKey: DefaultsKey.keystrokeIgnoredShortcuts),
           let decodedIgnoredKeys = try? Self.jsonDecoder.decode([KeyShortcut].self, from: ignoredKeysData) {
            loadedIgnoredShortcuts = decodedIgnoredKeys
        } else {
            loadedIgnoredShortcuts = []
        }
        self.keystrokeIgnoredShortcuts = loadedIgnoredShortcuts
        self.ignoredKeystrokeShortcuts = Set(loadedIgnoredShortcuts)

        self.showCameraOverlay = defaults.bool(forKey: DefaultsKey.showCameraOverlay)
        let legacySelectedID = defaults.string(forKey: DefaultsKey.selectedCameraID) ?? ""
        let rawEnabled: [String]
        if let savedEnabled = defaults.stringArray(forKey: DefaultsKey.enabledCameraIDs) {
            rawEnabled = Self.deduplicatedPreservingOrder(savedEnabled)
        } else if !legacySelectedID.isEmpty {
            rawEnabled = [legacySelectedID]
        } else {
            rawEnabled = []
        }
        if let savedSelected = defaults.stringArray(forKey: DefaultsKey.selectedCameraIDs) {
            let dedupedSelected = Self.deduplicatedPreservingOrder(savedSelected)
            let allowedSet = Set(dedupedSelected)
            self.selectedCameraIDs = dedupedSelected
            self.enabledCameraIDs = rawEnabled.filter { allowedSet.contains($0) }
        } else {
            // Migrate existing users cleanly: previously enabled cameras remain explicitly selected.
            self.selectedCameraIDs = rawEnabled
            self.enabledCameraIDs = rawEnabled
        }
        self.knownCameraNames = (defaults.dictionary(forKey: DefaultsKey.knownCameraNames) as? [String: String]) ?? [:]
        self.editingCameraID = legacySelectedID
        if let profileData = defaults.data(forKey: DefaultsKey.cameraProfiles),
           let decodedProfiles = try? Self.jsonDecoder.decode([String: CameraDeviceProfile].self, from: profileData) {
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
           let decodedSaved = try? Self.jsonDecoder.decode(SavedSubControlState.self, from: savedData) {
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
        if defaults.object(forKey: DefaultsKey.virtualDisplayAutoHideMenuBar) != nil {
            self.virtualDisplayAutoHideMenuBar = defaults.bool(forKey: DefaultsKey.virtualDisplayAutoHideMenuBar)
        } else {
            self.virtualDisplayAutoHideMenuBar = defaults.bool(forKey: DefaultsKey.legacyRecordingAutoHideMenuBar)
        }
        if defaults.object(forKey: DefaultsKey.virtualDisplayAutoHideDock) != nil {
            self.virtualDisplayAutoHideDock = defaults.bool(forKey: DefaultsKey.virtualDisplayAutoHideDock)
        } else {
            self.virtualDisplayAutoHideDock = defaults.bool(forKey: DefaultsKey.legacyRecordingAutoHideDock)
        }

        self.recordingSaveDirectoryPath = defaults.string(forKey: DefaultsKey.recordingSaveDirectoryPath) ?? ""
        self.recordingFrameRate = defaults.string(forKey: DefaultsKey.recordingFrameRate)
            .flatMap(RecordingFrameRate.init(rawValue:)) ?? .fps60
        self.recordingCodec = defaults.string(forKey: DefaultsKey.recordingCodec)
            .flatMap(RecordingCodec.init(rawValue:)) ?? .hevc
        self.recordingFileFormat = defaults.string(forKey: DefaultsKey.recordingFileFormat)
            .flatMap(RecordingFileFormat.init(rawValue:)) ?? .mp4
        self.recordingResolutionScale = defaults.string(forKey: DefaultsKey.recordingResolutionScale)
            .flatMap(RecordingResolutionScale.init(rawValue:)) ?? .nativeHiDPI
        self.recordingColorProfile = defaults.string(forKey: DefaultsKey.recordingColorProfile)
            .flatMap(RecordingColorProfile.init(rawValue:)) ?? .displayP3
        self.recordingQuality = defaults.string(forKey: DefaultsKey.recordingQuality)
            .flatMap(RecordingQuality.init(rawValue:)) ?? .high
        if defaults.object(forKey: DefaultsKey.recording10BitHEVC) != nil {
            self.recording10BitHEVC = defaults.bool(forKey: DefaultsKey.recording10BitHEVC)
        } else {
            self.recording10BitHEVC = true
        }
        self.recordingTargetDisplayID = defaults.string(forKey: DefaultsKey.recordingTargetDisplayID) ?? ""
        if defaults.object(forKey: DefaultsKey.recordSystemAudio) != nil {
            self.recordSystemAudio = defaults.bool(forKey: DefaultsKey.recordSystemAudio)
        } else {
            self.recordSystemAudio = true
        }
        self.hasUsedScreenRecording = defaults.bool(forKey: DefaultsKey.hasUsedScreenRecording)
        self.recordMicrophone = defaults.bool(forKey: DefaultsKey.recordMicrophone)
        self.selectedMicrophoneID = defaults.string(forKey: DefaultsKey.selectedMicrophoneID) ?? ""
        if defaults.object(forKey: DefaultsKey.recordingAutoBoostMicVolume) != nil {
            self.recordingAutoBoostMicVolume = defaults.bool(forKey: DefaultsKey.recordingAutoBoostMicVolume)
        } else {
            self.recordingAutoBoostMicVolume = true
        }
        if defaults.object(forKey: DefaultsKey.recordingMicrophoneVoiceIsolation) != nil {
            self.recordingMicrophoneVoiceIsolation = defaults.bool(forKey: DefaultsKey.recordingMicrophoneVoiceIsolation)
        } else {
            self.recordingMicrophoneVoiceIsolation = true
        }
        self.recordingSeparateAudioTracks = defaults.bool(forKey: DefaultsKey.recordingSeparateAudioTracks)
        if defaults.object(forKey: DefaultsKey.recordingShowCursor) != nil {
            self.recordingShowCursor = defaults.bool(forKey: DefaultsKey.recordingShowCursor)
        } else {
            self.recordingShowCursor = true
        }
        if defaults.object(forKey: DefaultsKey.recordingHideToolbar) != nil {
            self.recordingHideToolbar = defaults.bool(forKey: DefaultsKey.recordingHideToolbar)
        } else {
            self.recordingHideToolbar = true
        }
        if defaults.object(forKey: DefaultsKey.recordingRevealOnFinish) != nil {
            self.recordingRevealOnFinish = defaults.bool(forKey: DefaultsKey.recordingRevealOnFinish)
        } else {
            self.recordingRevealOnFinish = true
        }
        self.recordingAutoEnable720pHiDPI = defaults.bool(forKey: DefaultsKey.recordingAutoEnable720pHiDPI)

        self.connectedDisplays = DisplayInfo.connectedDisplays()

        var loadedShortcuts: [ShortcutAction: KeyShortcut] = [:]
        for action in ShortcutAction.allCases {
            loadedShortcuts[action] = action.defaultShortcut
        }
        if let data = defaults.data(forKey: DefaultsKey.customShortcuts),
           let decoded = try? Self.jsonDecoder.decode([String: KeyShortcut].self, from: data) {
            for (raw, value) in decoded {
                if let action = ShortcutAction(rawValue: raw) {
                    loadedShortcuts[action] = value
                }
            }
        } else if let legacyData = defaults.data(forKey: DefaultsKey.globalHotkey),
                  let legacyToggle = try? Self.jsonDecoder.decode(KeyShortcut.self, from: legacyData) {
            loadedShortcuts[.toggleOverlay] = legacyToggle
        }
        if !defaults.bool(forKey: DefaultsKey.migratedToggleAppEnabledFromF8) {
            let legacyF8 = KeyShortcut(keyCode: UInt32(kVK_F8), carbonModifiers: 0)
            if loadedShortcuts[.toggleAppEnabled] == legacyF8 {
                loadedShortcuts[.toggleAppEnabled] = ShortcutAction.toggleAppEnabled.defaultShortcut
                let encodedMap = Dictionary(uniqueKeysWithValues: loadedShortcuts.map { ($0.key.rawValue, $0.value) })
                if let data = try? Self.jsonEncoder.encode(encodedMap) {
                    defaults.set(data, forKey: DefaultsKey.customShortcuts)
                }
            }
            defaults.set(true, forKey: DefaultsKey.migratedToggleAppEnabledFromF8)
        }
        self.shortcuts = loadedShortcuts
    }

    isolated deinit {
        flushPendingPersistence()
    }

    // MARK: - Persistence Debouncing

    private func persist(_ value: Any?, forKey key: String) {
        guard !isResettingDefaults else { return }
        defaults.set(value, forKey: key)
    }

    private func persistEncoded<T: Encodable>(_ value: T, forKey key: String) {
        guard !isResettingDefaults else { return }
        if let data = try? Self.jsonEncoder.encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private func notifyChangedGlobalHotkeys(
        from oldShortcuts: [ShortcutAction: KeyShortcut],
        to newShortcuts: [ShortcutAction: KeyShortcut]
    ) {
        if let appToggle = newShortcuts[.toggleAppEnabled], appToggle != oldShortcuts[.toggleAppEnabled] {
            onAppEnabledHotkeyChanged?(appToggle)
        }
        if let toggle = newShortcuts[.toggleOverlay], toggle != oldShortcuts[.toggleOverlay] {
            onHotkeyChanged?(toggle)
        }
        if let ksToggle = newShortcuts[.toggleKeystrokes], ksToggle != oldShortcuts[.toggleKeystrokes] {
            onKeystrokesHotkeyChanged?(ksToggle)
        }
        if let camToggle = newShortcuts[.toggleCamera], camToggle != oldShortcuts[.toggleCamera] {
            onCameraHotkeyChanged?(camToggle)
        }
        if let camCycle = newShortcuts[.cycleCameraPosition], camCycle != oldShortcuts[.cycleCameraPosition] {
            onCameraCyclePositionHotkeyChanged?(camCycle)
        }
        if let recToggle = newShortcuts[.toggleRecording], recToggle != oldShortcuts[.toggleRecording] {
            onRecordingHotkeyChanged?(recToggle)
        }
    }

    private func scheduleDebouncedWrite(forKey key: String, write: @escaping @MainActor () -> Void) {
        guard !isResettingDefaults else { return }
        guard shouldDebouncePersistence else {
            write()
            return
        }
        pendingWrites[key] = write
        pendingPersistenceTask?.cancel()
        pendingPersistenceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.persistenceDebounceDuration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flushPendingPersistence()
        }
    }

    /// Synchronously flushes all coalesced `UserDefaults` writes immediately (call on terminate or restart).
    func flushPendingPersistence() {
        pendingPersistenceTask?.cancel()
        pendingPersistenceTask = nil
        guard !pendingWrites.isEmpty else { return }
        let writes = pendingWrites
        pendingWrites.removeAll()
        for write in writes.values {
            write()
        }
    }

    /// Resets all persisted user preferences in `SessionState` back to factory defaults while
    /// preserving saved `.wb` files, recordings, and onboarding completion.
    func resetAllSettingsToDefaults() {
        // Cancel pending debounced writes first so stale values cannot overwrite cleared defaults.
        pendingPersistenceTask?.cancel()
        pendingPersistenceTask = nil
        pendingWrites.removeAll()

        let keysToRemove: [String] = [
            DefaultsKey.penColor,
            DefaultsKey.lightBoardPalette,
            DefaultsKey.darkBoardPalette,
            DefaultsKey.selectedBoardPaletteIndex,
            DefaultsKey.penWidth,
            DefaultsKey.sharpieColor,
            DefaultsKey.sharpiePersistent,
            DefaultsKey.sharpieFadeDuration,
            DefaultsKey.focusRadius,
            DefaultsKey.focusDimOpacity,
            DefaultsKey.autoClearOnHide,
            DefaultsKey.pencilOnlyMode,
            DefaultsKey.pencilOnlyDisplayIDs,
            DefaultsKey.diagnosticLoggingEnabled,
            DefaultsKey.defaultBoardStyle,
            DefaultsKey.boardPattern,
            DefaultsKey.boardPatternSize,
            DefaultsKey.boardWarmPaper,
            DefaultsKey.strokeSmoothing,
            DefaultsKey.whiteboardAutoSaveEnabled,
            DefaultsKey.whiteboardSaveDirectoryPath,
            DefaultsKey.globalHotkey,
            DefaultsKey.customShortcuts,
            DefaultsKey.excludedDisplayIDs,
            DefaultsKey.showKeystrokes,
            DefaultsKey.keystrokeMaxCount,
            DefaultsKey.keystrokeDuration,
            DefaultsKey.keystrokePosition,
            DefaultsKey.keystrokeIgnoredApps,
            DefaultsKey.keystrokeIgnoredShortcuts,
            DefaultsKey.showCameraOverlay,
            DefaultsKey.selectedCameraIDs,
            DefaultsKey.enabledCameraIDs,
            DefaultsKey.selectedCameraID,
            DefaultsKey.knownCameraNames,
            DefaultsKey.cameraProfiles,
            DefaultsKey.virtualDisplayPreset,
            DefaultsKey.virtualDisplayAutoMirror,
            DefaultsKey.virtualDisplayAutoHideMenuBar,
            DefaultsKey.virtualDisplayAutoHideDock,
            DefaultsKey.legacyRecordingAutoHideMenuBar,
            DefaultsKey.legacyRecordingAutoHideDock,
            DefaultsKey.isAppEnabled,
            DefaultsKey.savedSubControlState,
            DefaultsKey.fillOpacity,
            DefaultsKey.fillGapTolerance,
            DefaultsKey.fillOverlapMode,
            DefaultsKey.recordingSaveDirectoryPath,
            DefaultsKey.recordingFrameRate,
            DefaultsKey.recordingCodec,
            DefaultsKey.recordingFileFormat,
            DefaultsKey.recordingResolutionScale,
            DefaultsKey.recordingColorProfile,
            DefaultsKey.recordingQuality,
            DefaultsKey.recording10BitHEVC,
            DefaultsKey.recordingTargetDisplayID,
            DefaultsKey.recordSystemAudio,
            DefaultsKey.recordMicrophone,
            DefaultsKey.selectedMicrophoneID,
            DefaultsKey.recordingAutoBoostMicVolume,
            DefaultsKey.recordingMicrophoneVoiceIsolation,
            DefaultsKey.recordingSeparateAudioTracks,
            DefaultsKey.recordingShowCursor,
            DefaultsKey.recordingHideToolbar,
            DefaultsKey.recordingRevealOnFinish,
            DefaultsKey.recordingAutoEnable720pHiDPI,
            DefaultsKey.hasUsedScreenRecording
        ]
        let previousDiagnosticLogging = diagnosticLoggingEnabled
        let previousAppEnabled = isAppEnabled
        let previousBoardPattern = boardPattern
        let previousBoardPatternSize = boardPatternSize
        let previousBoardWarmPaper = boardWarmPaper
        let previousBoardMode = boardMode
        let previousShortcuts = shortcuts

        isResettingDefaults = true
        isBatchUpdatingCamera = true
        penColor = .red
        lightBoardPalette = BoardPaletteColor.defaultLightPalette
        darkBoardPalette = BoardPaletteColor.defaultDarkPalette
        selectedBoardPaletteIndex = 0
        penWidth = .medium
        fillOpacity = 0.25
        fillGapTolerance = 2.5
        fillOverlapMode = .replace
        sharpieColor = .red
        sharpiePersistent = true
        sharpieFadeDuration = 1.0
        focusRadius = 135
        focusDimOpacity = 0.62
        autoClearOnHide = false
        pencilOnlyMode = false
        pencilOnlyDisplayIDs = []
        diagnosticLoggingEnabled = false
        boardThemePreference = .system
        boardPattern = .dots
        boardPatternSize = Self.defaultBoardPatternSize
        boardWarmPaper = false
        strokeSmoothing = Self.defaultStrokeSmoothing
        whiteboardAutoSaveEnabled = true
        whiteboardSaveDirectoryPath = ""
        excludedDisplayIDs = []

        showKeystrokes = false
        keystrokeMaxCount = 5
        keystrokeDuration = 1.8
        keystrokePosition = .bottomCenter
        keystrokeIgnoredApps = []
        keystrokeIgnoredShortcuts = []

        showCameraOverlay = false
        selectedCameraIDs = []
        enabledCameraIDs = []
        knownCameraNames = [:]
        editingCameraID = ""
        cameraProfiles = [:]

        isAppEnabled = true
        savedSubControlState = SavedSubControlState()
        virtualDisplayPreset = .fhd1080
        virtualDisplayAutoMirror = true
        virtualDisplayAutoHideMenuBar = false
        virtualDisplayAutoHideDock = false

        recordingSaveDirectoryPath = ""
        recordingFrameRate = .fps60
        recordingCodec = .hevc
        recordingFileFormat = .mp4
        recordingResolutionScale = .nativeHiDPI
        recordingColorProfile = .displayP3
        recordingQuality = .high
        recording10BitHEVC = true
        recordingTargetDisplayID = ""
        recordSystemAudio = true
        recordMicrophone = false
        selectedMicrophoneID = ""
        recordingAutoBoostMicVolume = true
        recordingMicrophoneVoiceIsolation = true
        recordingSeparateAudioTracks = false
        recordingShowCursor = true
        recordingHideToolbar = true
        recordingRevealOnFinish = true
        recordingAutoEnable720pHiDPI = false
        hasUsedScreenRecording = false

        resetAllShortcuts()
        isBatchUpdatingCamera = false
        isResettingDefaults = false

        for key in keysToRemove {
            defaults.removeObject(forKey: key)
        }
        hasCompletedOnboarding = true
        refreshConnectedDisplays()
        if diagnosticLoggingEnabled != previousDiagnosticLogging {
            onDiagnosticLoggingChanged?(diagnosticLoggingEnabled)
        }
        if isAppEnabled != previousAppEnabled {
            onAppEnabledChanged?(isAppEnabled)
        }
        notifyChangedGlobalHotkeys(from: previousShortcuts, to: shortcuts)
        refreshSystemAppearance(applyIfBoardActive: false)
        if boardMode != .transparent {
            let resolvedBoard = preferredBoardStyle
            if boardMode != resolvedBoard {
                boardMode = resolvedBoard
            }
        }
        if boardPattern != previousBoardPattern
            || boardPatternSize != previousBoardPatternSize
            || boardWarmPaper != previousBoardWarmPaper
            || boardMode != previousBoardMode {
            onToolOrBoardChanged?()
        }
        onCameraConfigChanged?()
        onKeystrokesConfigChanged?()
        onDisplaySelectionChanged?()
        onVisualConfigChanged?()
        onFocusConfigChanged?()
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
        guard isAppEnabled || isOverlayVisible else { return }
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

    func refreshSystemAppearance(applyIfBoardActive: Bool = true) {
        let dark = systemDarkModeProvider()
        if isSystemDarkMode != dark {
            isSystemDarkMode = dark
        }
        guard applyIfBoardActive, boardThemePreference == .system, boardMode != .transparent else { return }
        let resolved = preferredBoardStyle
        if boardMode != resolved {
            setBoardMode(resolved, ensureVisible: false, updatePreference: false)
        }
    }

    func setBoardThemePreference(
        _ preference: BoardThemePreference,
        activateBoard: Bool = false,
        ensureVisible: Bool = false
    ) {
        refreshSystemAppearance(applyIfBoardActive: false)
        boardThemePreference = preference
        if activateBoard || boardMode != .transparent {
            setBoardMode(preferredBoardStyle, ensureVisible: ensureVisible, updatePreference: false)
        }
    }

    func setBoardMode(_ mode: BoardMode, ensureVisible: Bool = false, updatePreference: Bool = true) {
        boardMode = mode
        if mode != .transparent {
            if updatePreference {
                boardThemePreference = (mode == .blackboard) ? .dark : .light
            }
            let maxIdx = max(0, palette(for: mode).count - 1)
            if selectedBoardPaletteIndex > maxIdx {
                selectedBoardPaletteIndex = maxIdx
            }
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
            refreshSystemAppearance(applyIfBoardActive: false)
            setBoardMode(preferredBoardStyle, updatePreference: false)
        } else {
            setBoardMode(.transparent, updatePreference: false)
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

    func updateBoardPaletteColor(at index: Int, color: Color, for mode: BoardMode? = nil) {
        let targetMode = mode ?? boardMode
        if targetMode == .blackboard {
            guard darkBoardPalette.indices.contains(index) else { return }
            let existing = darkBoardPalette[index]
            darkBoardPalette[index] = BoardPaletteColor.fromSwiftUIColor(color, id: existing.id, name: existing.name)
        } else {
            guard lightBoardPalette.indices.contains(index) else { return }
            let existing = lightBoardPalette[index]
            lightBoardPalette[index] = BoardPaletteColor.fromSwiftUIColor(color, id: existing.id, name: existing.name)
        }
    }

    func addBoardPaletteColor(_ color: Color = Color(red: 0.08, green: 0.65, blue: 0.72), name: String? = nil, for mode: BoardMode? = nil) {
        let targetMode = mode ?? boardMode
        if targetMode == .blackboard {
            guard darkBoardPalette.count < 9 else { return }
            let label = name ?? "Color \(darkBoardPalette.count + 1)"
            let entry = BoardPaletteColor.fromSwiftUIColor(color, name: label)
            darkBoardPalette.append(entry)
            if boardMode == .blackboard || (boardMode == .transparent && mode == .blackboard) {
                selectedBoardPaletteIndex = darkBoardPalette.count - 1
            }
        } else {
            guard lightBoardPalette.count < 9 else { return }
            let label = name ?? "Color \(lightBoardPalette.count + 1)"
            let entry = BoardPaletteColor.fromSwiftUIColor(color, name: label)
            lightBoardPalette.append(entry)
            if boardMode == .whiteboard || (boardMode == .transparent && mode != .blackboard) {
                selectedBoardPaletteIndex = lightBoardPalette.count - 1
            }
        }
    }

    func removeBoardPaletteColor(at index: Int, for mode: BoardMode? = nil) {
        let targetMode = mode ?? boardMode
        if targetMode == .blackboard {
            guard darkBoardPalette.count > 1, darkBoardPalette.indices.contains(index) else { return }
            darkBoardPalette.remove(at: index)
            if (boardMode == .blackboard || (boardMode == .transparent && mode == .blackboard)) && selectedBoardPaletteIndex >= darkBoardPalette.count {
                selectedBoardPaletteIndex = darkBoardPalette.count - 1
            }
        } else {
            guard lightBoardPalette.count > 1, lightBoardPalette.indices.contains(index) else { return }
            lightBoardPalette.remove(at: index)
            if (boardMode == .whiteboard || (boardMode == .transparent && mode != .blackboard)) && selectedBoardPaletteIndex >= lightBoardPalette.count {
                selectedBoardPaletteIndex = lightBoardPalette.count - 1
            }
        }
    }

    func resetBoardPalette(for mode: BoardMode? = nil) {
        let targetMode = mode ?? boardMode
        if targetMode == .blackboard {
            darkBoardPalette = BoardPaletteColor.defaultDarkPalette
            if boardMode == .blackboard || (boardMode == .transparent && mode == .blackboard) {
                selectedBoardPaletteIndex = 0
            }
        } else {
            lightBoardPalette = BoardPaletteColor.defaultLightPalette
            if boardMode == .whiteboard || (boardMode == .transparent && mode != .blackboard) {
                selectedBoardPaletteIndex = 0
            }
        }
    }

    /// Cycles fill opacity through Tissue-Box presets: 25% → 50% → 75% → 100% → 25%.
    func cycleFillOpacity() {
        let options = Self.fillOpacityPresets
        if let idx = options.firstIndex(where: { abs($0 - fillOpacity) < 0.01 }) {
            fillOpacity = options[(idx + 1) % options.count]
        } else {
            fillOpacity = options[0]
        }
    }

    /// Cycles flood-fill gap closing: Strict (0) → Auto (2.5) → Wide (5.0) → Strict (0).
    func cycleFillGapTolerance() {
        if fillGapTolerance < 1.0 {
            fillGapTolerance = 2.5
        } else if fillGapTolerance < 4.0 {
            fillGapTolerance = 5.0
        } else {
            fillGapTolerance = 0
        }
    }

    var fillGapLabel: String {
        if fillGapTolerance < 1.0 { return "Strict" }
        if fillGapTolerance < 4.0 { return "Auto" }
        return "Wide"
    }

    var fillGapSymbolName: String {
        if fillGapTolerance < 1.0 { return "lock.fill" }
        if fillGapTolerance < 4.0 { return "wand.and.stars" }
        return "arrow.left.and.right"
    }

    func undo() {
        onUndo?()
    }

    func redo() {
        onRedo?()
    }

    func adjustFocusRadius(by delta: CGFloat) {
        guard delta.isFinite else { return }
        focusRadius = Self.clampFinite(focusRadius + delta, to: Self.focusRadiusRange, fallback: focusRadius)
    }

    /// Selects a color by 1-based number key (1–9 on Whiteboard/Blackboard; 1–5 for Pen and 1–4 for Sharpie on screen).
    @discardableResult
    func selectColor(numberKey: Int) -> Bool {
        let index = numberKey - 1
        guard index >= 0 else { return false }

        if boardMode != .transparent {
            guard index < boardPalette.count else { return false }
            selectedBoardPaletteIndex = index
            return true
        }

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
        let updated = DisplayInfo.connectedDisplays()
        guard connectedDisplays != updated else { return }
        connectedDisplays = updated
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
        guard isAppEnabled else { return }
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

    func addIgnoredKeystroke(_ shortcut: KeyShortcut) {
        guard !keystrokeIgnoredShortcuts.contains(shortcut) else { return }
        keystrokeIgnoredShortcuts.append(shortcut)
    }

    func removeIgnoredKeystroke(_ shortcut: KeyShortcut) {
        keystrokeIgnoredShortcuts.removeAll { $0 == shortcut }
    }

    func clearIgnoredKeystrokes() {
        keystrokeIgnoredShortcuts.removeAll()
    }

    // MARK: - Camera Overlay Helpers

    static let defaultCameraProfileKey = "default"

    func isCameraSelected(_ cameraID: String) -> Bool {
        selectedCameraIDs.contains(cameraID)
    }

    func setCameraSelected(_ selected: Bool, for cameraID: String, name: String? = nil) {
        guard !cameraID.isEmpty else { return }
        var didChange = false
        do {
            isBatchUpdatingCamera = true
            defer { isBatchUpdatingCamera = false }

            if selected {
                if let name, !name.isEmpty, knownCameraNames[cameraID] != name {
                    knownCameraNames[cameraID] = name
                }
                if !selectedCameraIDs.contains(cameraID) {
                    assignDefaultCameraCornerIfNeeded(for: cameraID)
                    selectedCameraIDs.append(cameraID)
                    didChange = true
                }
                if !enabledCameraIDs.contains(cameraID) {
                    enabledCameraIDs.append(cameraID)
                    didChange = true
                }
                if editingCameraID.isEmpty {
                    editingCameraID = cameraID
                }
            } else {
                let prevSelected = selectedCameraIDs.count
                let prevEnabled = enabledCameraIDs.count
                selectedCameraIDs.removeAll { $0 == cameraID }
                enabledCameraIDs.removeAll { $0 == cameraID }
                didChange = (selectedCameraIDs.count != prevSelected) || (enabledCameraIDs.count != prevEnabled)
                if editingCameraID == cameraID {
                    editingCameraID = selectedCameraIDs.first ?? ""
                }
            }
        }
        if didChange {
            onCameraConfigChanged?()
        }
    }

    func rememberCameraNames(_ devices: [CameraDeviceInfo]) {
        guard !selectedCameraIDs.isEmpty, !devices.isEmpty else { return }
        let selectedSet = Set(selectedCameraIDs)
        var updated = knownCameraNames
        var changed = false
        for device in devices where selectedSet.contains(device.id) && !device.name.isEmpty {
            if updated[device.id] != device.name {
                updated[device.id] = device.name
                changed = true
            }
        }
        if changed {
            knownCameraNames = updated
        }
    }

    func displayName(forCameraID cameraID: String, connectedDevices: [CameraDeviceInfo]) -> String {
        if let live = connectedDevices.first(where: { $0.id == cameraID }) {
            return live.name
        }
        if let remembered = knownCameraNames[cameraID], !remembered.isEmpty {
            return remembered
        }
        return "Saved Camera"
    }

    private func assignDefaultCameraCornerIfNeeded(for cameraID: String) {
        guard cameraProfiles[cameraID] == nil else { return }
        let occupiedIDs = selectedCameraIDs.isEmpty ? enabledCameraIDs : selectedCameraIDs
        let usedPositions = Set(occupiedIDs.map { profile(for: $0).position })
        let preferredCorner = CameraSmartPosition.cornerCycleOrder.first { !usedPositions.contains($0) }
            ?? CameraSmartPosition.allCases.first { !usedPositions.contains($0) }
            ?? .bottomRight
        var newProfile = CameraDeviceProfile.default
        newProfile.position = preferredCorner
        cameraProfiles[cameraID] = newProfile
    }

    func isCameraEnabled(_ cameraID: String) -> Bool {
        selectedCameraIDs.contains(cameraID) && enabledCameraIDs.contains(cameraID)
    }

    func setCameraEnabled(_ enabled: Bool, for cameraID: String) {
        guard !cameraID.isEmpty else { return }
        var didChange = false
        do {
            isBatchUpdatingCamera = true
            defer { isBatchUpdatingCamera = false }

            if enabled {
                if !selectedCameraIDs.contains(cameraID) {
                    assignDefaultCameraCornerIfNeeded(for: cameraID)
                    selectedCameraIDs.append(cameraID)
                    didChange = true
                }
                if !enabledCameraIDs.contains(cameraID) {
                    assignDefaultCameraCornerIfNeeded(for: cameraID)
                    enabledCameraIDs.append(cameraID)
                    didChange = true
                }
                if editingCameraID.isEmpty {
                    editingCameraID = cameraID
                }
            } else {
                let previousCount = enabledCameraIDs.count
                enabledCameraIDs.removeAll { $0 == cameraID }
                didChange = enabledCameraIDs.count != previousCount
            }
        }
        if didChange {
            onCameraConfigChanged?()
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
        guard isAppEnabled else { return }
        showCameraOverlay.toggle()
    }

    func toggleAppEnabled() {
        onToggleAppEnabled?()
    }

    // MARK: - Screen Recording Helpers

    func toggleRecording() {
        onToggleRecording?()
    }

    func recordingConfigurationSnapshot() -> RecordingConfigurationSnapshot {
        RecordingConfigurationSnapshot(
            saveDirectoryURL: resolvedRecordingSaveDirectoryURL,
            frameRate: recordingFrameRate,
            codec: recordingCodec,
            fileFormat: recordingFileFormat,
            resolutionScale: recordingResolutionScale,
            colorProfile: recordingColorProfile,
            quality: recordingQuality,
            use10BitHEVC: recording10BitHEVC,
            targetDisplayPersistentID: recordingTargetDisplayID.isEmpty ? nil : recordingTargetDisplayID,
            captureSystemAudio: recordSystemAudio,
            captureMicrophone: recordMicrophone,
            microphoneDeviceID: selectedMicrophoneID.isEmpty ? nil : selectedMicrophoneID,
            autoBoostMicrophoneVolume: recordingAutoBoostMicVolume,
            enableMicrophoneVoiceIsolation: recordingMicrophoneVoiceIsolation,
            separateAudioTracks: recordingSeparateAudioTracks,
            showCursor: recordingShowCursor,
            hideToolbar: recordingHideToolbar,
            revealOnFinish: recordingRevealOnFinish,
            autoEnable720pHiDPIVirtualScreen: recordingAutoEnable720pHiDPI,
            virtualDisplayAutoMirror: virtualDisplayAutoMirror,
            virtualDisplayAutoHideMenuBar: virtualDisplayAutoHideMenuBar,
            virtualDisplayAutoHideDock: virtualDisplayAutoHideDock
        )
    }

    func snapCamera(_ cameraID: String, to position: CameraSmartPosition) {
        let key = cameraID.isEmpty ? Self.defaultCameraProfileKey : cameraID
        var updated = profile(for: key)
        updated.position = position
        updated.customOrigin = nil
        do {
            isBatchUpdatingCamera = true
            defer { isBatchUpdatingCamera = false }
            cameraProfiles[key] = updated.clamped()
        }
        onCameraPositionChanged?(cameraID, true)
    }

    func cycleCameraPosition(for cameraID: String) {
        let current = profile(for: cameraID)
        let next = current.customOrigin != nil ? current.position : current.position.nextCorner
        snapCamera(cameraID, to: next)
    }

    func cycleAllCameraPositions() {
        let targets = enabledCameraIDs.isEmpty ? [Self.defaultCameraProfileKey] : enabledCameraIDs
        var updatedProfiles = cameraProfiles
        for id in targets {
            let key = id.isEmpty ? Self.defaultCameraProfileKey : id
            let current = (updatedProfiles[key] ?? .default).clamped()
            var updated = current
            updated.position = current.customOrigin != nil ? current.position : current.position.nextCorner
            updated.customOrigin = nil
            updatedProfiles[key] = updated.clamped()
        }
        do {
            isBatchUpdatingCamera = true
            defer { isBatchUpdatingCamera = false }
            cameraProfiles = updatedProfiles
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
