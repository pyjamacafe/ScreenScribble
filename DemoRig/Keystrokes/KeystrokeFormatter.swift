import AppKit
import Carbon.HIToolbox

/// Pure formatter converting key events into clean, readable macOS keycap labels.
enum KeystrokeFormatter {
    private static let controlCharacters = CharacterSet.controlCharacters

    private static func isPrintableScalar(_ scalar: UnicodeScalar) -> Bool {
        guard !controlCharacters.contains(scalar) else { return false }
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    /// Formats a live or synthesized `NSEvent` using layout-aware unmodified characters
    /// (`characters(byApplyingModifiers: [])` with `UCKeyTranslate` dead-key fallback)
    /// so Shift+Command chords like `⇧⌘3` and `⇧⌘/` render base keycaps (`3`, `/`) instead of `#`, `?`.
    @MainActor
    static func format(event: NSEvent) -> String? {
        let keyCode = event.keyCode
        let modifiers = event.modifierFlags

        // Fast path for non-printable, keypad, and mode keys without querying keyboard layout tables.
        if let special = specialKeyLabel(for: Int(keyCode)) {
            let relevant = modifiers.intersection([.command, .control, .option, .shift])
            return modifierPrefix(for: relevant) + special
        }

        let unmodified = unmodifiedKeyCharacters(for: event)
        let typed = typedKeyCharacters(for: event)

        return format(
            keyCode: keyCode,
            modifiers: modifiers,
            characters: typed,
            unmodifiedCharacters: unmodified
        )
    }

    /// Pure, deterministic keycap formatter suitable for direct unit testing without live input sources.
    /// - Parameters:
    ///   - keyCode: Virtual key code (`kVK_*`).
    ///   - modifiers: Active event modifier flags.
    ///   - characters: Typed character(s) produced by the event (may be empty for dead keys).
    ///   - unmodifiedCharacters: Layout-translated character(s) with zero modifiers (`[]`), i.e. without Shift.
    ///   - charactersIgnoringModifiers: Legacy `NSEvent.charactersIgnoringModifiers` fallback (retains Shift on macOS).
    static func format(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?,
        unmodifiedCharacters: String? = nil,
        charactersIgnoringModifiers: String? = nil
    ) -> String? {
        let relevant = modifiers.intersection([.command, .control, .option, .shift])
        let hasNonShiftModifier = !relevant.intersection([.command, .control, .option]).isEmpty

        // Special/non-printable and numeric keypad keys always get clean labels with any active modifiers.
        if let special = specialKeyLabel(for: Int(keyCode)) {
            return modifierPrefix(for: relevant) + special
        }

        // Modifier chords (⌘, ⌃, ⌥) render canonical modifiers + unmodified uppercase key symbol.
        if hasNonShiftModifier {
            let keyLabel: String
            if let base = sanitizedChordKeyLabel(from: unmodifiedCharacters) {
                keyLabel = base
            } else if let legacy = sanitizedLegacyChordKeyLabel(
                from: charactersIgnoringModifiers,
                hasShift: relevant.contains(.shift)
            ) {
                keyLabel = legacy
            } else {
                keyLabel = fallbackKeyLabel(for: Int(keyCode))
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

        // Dead-key plain typing fallback: `NSEvent.characters` is empty while awaiting composition,
        // so display the dead key's spacing accent/base glyph if resolved, rather than falling back to `Key(N)`.
        if let deadKeyBase = unmodifiedCharacters,
           !deadKeyBase.isEmpty,
           deadKeyBase.unicodeScalars.allSatisfy(isPrintableScalar) {
            if deadKeyBase == " " {
                return relevant.contains(.shift) ? "⇧␣" : "␣"
            }
            if relevant.contains(.shift) {
                if deadKeyBase.lowercased() != deadKeyBase.uppercased() {
                    let upper = deadKeyBase.uppercased()
                    return upper.count > 1 ? deadKeyBase : upper
                }
                return "⇧" + deadKeyBase
            }
            return deadKeyBase
        }

        return modifierPrefix(for: relevant) + fallbackKeyLabel(for: Int(keyCode))
    }

    // MARK: - Layout & Dead-Key Translation

    @MainActor
    static func unmodifiedKeyCharacters(for event: NSEvent) -> String? {
        if let unmod = event.characters(byApplyingModifiers: []),
           !unmod.isEmpty,
           unmod.unicodeScalars.allSatisfy(isPrintableScalar) {
            return unmod
        }
        return layoutDisplayCharacters(keyCode: event.keyCode, shift: false)
    }

    @MainActor
    private static func typedKeyCharacters(for event: NSEvent) -> String? {
        if let chars = event.characters,
           !chars.isEmpty,
           chars.unicodeScalars.allSatisfy(isPrintableScalar) {
            return chars
        }
        let hasNonShift = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        guard !hasNonShift else {
            return event.characters
        }
        return layoutDisplayCharacters(
            keyCode: event.keyCode,
            shift: event.modifierFlags.contains(.shift)
        )
    }

    /// Resolves the printable keycap glyph (including spacing glyphs for dead keys) from the current
    /// macOS keyboard layout via `UCKeyTranslate`.
    @MainActor
    static func layoutDisplayCharacters(keyCode: UInt16, shift: Bool = false) -> String? {
        guard let unmanagedSource = TISCopyCurrentKeyboardLayoutInputSource() else {
            return nil
        }
        let source = unmanagedSource.takeRetainedValue()
        return withExtendedLifetime(source) {
            guard let rawData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
                return nil
            }
            let layoutData = unsafeBitCast(rawData, to: CFData.self)
            guard let bytePtr = CFDataGetBytePtr(layoutData) else {
                return nil
            }
            return bytePtr.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layoutPtr in
                translateKeyDisplay(layoutPtr: layoutPtr, keyCode: keyCode, shift: shift)
            }
        }
    }

    static func translateKeyDisplay(
        layoutPtr: UnsafePointer<UCKeyboardLayout>,
        keyCode: UInt16,
        shift: Bool = false,
        keyboardType: UInt32 = UInt32(LMGetKbdType())
    ) -> String? {
        let modifierKeyState: UInt32 = shift ? UInt32((shiftKey >> 8) & 0xFF) : 0
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 8)
        var actualLength: Int = 0

        let displayStatus = UCKeyTranslate(
            layoutPtr,
            keyCode,
            UInt16(kUCKeyActionDisplay),
            modifierKeyState,
            keyboardType,
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            chars.count,
            &actualLength,
            &chars
        )
        if displayStatus == noErr, actualLength > 0 {
            let candidate = String(utf16CodeUnits: chars, count: Int(actualLength))
            if candidate.unicodeScalars.allSatisfy(isPrintableScalar) {
                return candidate
            }
        }

        // Fallback for third-party 'uchr' layouts that only emit dead-key terminators on kUCKeyActionDown:
        // enter the dead-key state and flush its spacing accent with Space.
        deadKeyState = 0
        actualLength = 0
        let downStatus = UCKeyTranslate(
            layoutPtr,
            keyCode,
            UInt16(kUCKeyActionDown),
            modifierKeyState,
            keyboardType,
            0,
            &deadKeyState,
            chars.count,
            &actualLength,
            &chars
        )
        if downStatus == noErr, actualLength == 0, deadKeyState != 0 {
            let flushStatus = UCKeyTranslate(
                layoutPtr,
                UInt16(kVK_Space),
                UInt16(kUCKeyActionDown),
                0,
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &actualLength,
                &chars
            )
            if flushStatus == noErr, actualLength > 0 {
                let flushed = String(utf16CodeUnits: chars, count: Int(actualLength))
                    .trimmingCharacters(in: .whitespaces)
                if !flushed.isEmpty, flushed.unicodeScalars.allSatisfy(isPrintableScalar) {
                    return flushed
                }
            }
        }

        return nil
    }

    // MARK: - Helpers & Key Tables

    private static func sanitizedChordKeyLabel(from candidate: String?) -> String? {
        guard let candidate,
              candidate.count == 1,
              candidate.unicodeScalars.allSatisfy(isPrintableScalar) else {
            return nil
        }
        if candidate == " " {
            return "␣"
        }
        let upper = candidate.uppercased()
        // Avoid expanding single-character eszett ("ß") into two-character "SS" on German chords.
        return upper.count > 1 ? candidate : upper
    }

    private static func sanitizedLegacyChordKeyLabel(from candidate: String?, hasShift: Bool) -> String? {
        guard let candidate else { return nil }
        if hasShift {
            // `NSEvent.charactersIgnoringModifiers` retains Shift (e.g. "#" for ⇧⌘3, "?" for ⇧⌘/).
            // Only accept it when Shift merely altered alphabetic case.
            guard candidate.lowercased() != candidate.uppercased() else {
                return nil
            }
        }
        return sanitizedChordKeyLabel(from: candidate)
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
        case kVK_Return: return "↩"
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
        case kVK_ContextualMenu: return "Menu"
        // Numeric keypad keys
        case kVK_ANSI_Keypad0: return "Num 0"
        case kVK_ANSI_Keypad1: return "Num 1"
        case kVK_ANSI_Keypad2: return "Num 2"
        case kVK_ANSI_Keypad3: return "Num 3"
        case kVK_ANSI_Keypad4: return "Num 4"
        case kVK_ANSI_Keypad5: return "Num 5"
        case kVK_ANSI_Keypad6: return "Num 6"
        case kVK_ANSI_Keypad7: return "Num 7"
        case kVK_ANSI_Keypad8: return "Num 8"
        case kVK_ANSI_Keypad9: return "Num 9"
        case kVK_ANSI_KeypadDecimal: return "Num ."
        case kVK_ANSI_KeypadMultiply: return "Num *"
        case kVK_ANSI_KeypadPlus: return "Num +"
        case kVK_ANSI_KeypadClear: return "Num Clear"
        case kVK_ANSI_KeypadDivide: return "Num /"
        case kVK_ANSI_KeypadEnter: return "Num Enter"
        case kVK_ANSI_KeypadMinus: return "Num -"
        case kVK_ANSI_KeypadEquals: return "Num ="
        case kVK_JIS_KeypadComma: return "Num ,"
        // JIS IME mode keys
        case kVK_JIS_Eisu: return "Eisu"
        case kVK_JIS_Kana: return "Kana"
        // Media / volume keys
        case kVK_VolumeUp: return "Vol +"
        case kVK_VolumeDown: return "Vol -"
        case kVK_Mute: return "Mute"
        default: return nil
        }
    }

    private static func fallbackKeyLabel(for keyCode: Int) -> String {
        if let special = specialKeyLabel(for: keyCode) {
            return special
        }
        switch keyCode {
        case kVK_ISO_Section: return "§"
        case kVK_JIS_Yen: return "¥"
        case kVK_JIS_Underscore: return "_"
        case kVK_CapsLock: return "⇪"
        case kVK_Function: return "fn"
        case kVK_Command, kVK_RightCommand: return "⌘"
        case kVK_Shift, kVK_RightShift: return "⇧"
        case kVK_Option, kVK_RightOption: return "⌥"
        case kVK_Control, kVK_RightControl: return "⌃"
        default:
            return KeyShortcut.keyLabel(for: UInt32(keyCode))
        }
    }
}
