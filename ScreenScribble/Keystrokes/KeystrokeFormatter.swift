import AppKit
import Carbon.HIToolbox

/// Pure formatter converting key events into clean, readable macOS keycap labels.
enum KeystrokeFormatter {
    private static let controlCharacters = CharacterSet.controlCharacters

    private static func isPrintableScalar(_ scalar: UnicodeScalar) -> Bool {
        guard !controlCharacters.contains(scalar) else { return false }
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    static func format(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?,
        charactersIgnoringModifiers: String?
    ) -> String? {
        let relevant = modifiers.intersection([.command, .control, .option, .shift])
        let hasNonShiftModifier = !relevant.intersection([.command, .control, .option]).isEmpty

        // Special/non-printable keys always get clean macOS glyphs with any active modifiers.
        if let special = specialKeyLabel(for: Int(keyCode)) {
            return modifierPrefix(for: relevant) + special
        }

        // Modifier chords (⌘, ⌃, ⌥) render canonical modifiers + uppercase key symbol.
        if hasNonShiftModifier {
            let keyLabel: String
            if let base = charactersIgnoringModifiers,
               base.count == 1,
               base.unicodeScalars.allSatisfy(isPrintableScalar) {
                keyLabel = base.uppercased()
            } else {
                keyLabel = KeyShortcut.keyLabel(for: UInt32(keyCode))
            }
            return modifierPrefix(for: relevant) + keyLabel
        }

        // Plain typing (with or without Shift): display the actual typed character directly (e.g. "a", "A", "!").
        if let chars = characters,
           !chars.isEmpty,
           chars.unicodeScalars.allSatisfy(isPrintableScalar) {
            if chars == " " {
                return "␣"
            }
            return chars
        }

        return KeyShortcut.keyLabel(for: UInt32(keyCode))
    }

    private static func modifierPrefix(for flags: NSEvent.ModifierFlags) -> String {
        var prefix = ""
        if flags.contains(.control) { prefix += "⌃" }
        if flags.contains(.option) { prefix += "⌥" }
        if flags.contains(.shift) { prefix += "⇧" }
        if flags.contains(.command) { prefix += "⌘" }
        return prefix
    }

    private static func specialKeyLabel(for keyCode: Int) -> String? {
        switch keyCode {
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Space: return "␣"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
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
        case kVK_Help: return "Help"
        case kVK_ANSI_KeypadClear: return "⌧"
        default: return nil
        }
    }
}
