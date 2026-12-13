import Carbon.HIToolbox
import Foundation

/// Zero-overhead global hotkey registration using Carbon's RegisterEventHotKey.
/// Supports multiple independent global shortcuts (e.g. Toggle Overlay and Toggle Keystrokes)
/// without requiring Accessibility permissions and with 0% idle CPU.
@MainActor
final class HotkeyManager {
    private final class WeakBox {
        weak var value: HotkeyManager?
        init(_ value: HotkeyManager) {
            self.value = value
        }
    }

    private static var nextSignature: OSType = 0x53530001 // 'SS\0\1'
    private static var instances: [OSType: WeakBox] = [:]

    private let signature: OSType
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: @MainActor () -> Void] = [:]

    var registeredIDs: Set<UInt32> {
        Set(hotKeyRefs.keys)
    }

    init() {
        let assigned = Self.nextSignature
        Self.nextSignature &+= 1
        if Self.nextSignature == 0 {
            Self.nextSignature = 0x53530001
        }
        self.signature = assigned
    }

    isolated deinit {
        unregisterAll()
    }

    func register(id: UInt32 = 1, shortcut: KeyShortcut, onTrigger: @escaping @MainActor () -> Void) {
        unregister(id: id)
        guard ensureHandlerInstalled() else { return }

        let hkID = EventHotKeyID(signature: signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[id] = ref
            handlers[id] = onTrigger
        } else {
            DiagnosticLogger.shared.log(
                "hotkey",
                "registerFailed",
                details: "id=\(id) shortcut=\(shortcut.displayString) status=\(status)"
            )
        }
    }

    func unregister(id: UInt32) {
        if let ref = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        handlers.removeValue(forKey: id)
    }

    func unregisterAll() {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        Self.instances.removeValue(forKey: signature)
    }

    private func ensureHandlerInstalled() -> Bool {
        if eventHandlerRef != nil { return true }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let signatureTag = UnsafeMutableRawPointer(bitPattern: UInt(signature))
        var installedRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                let expectedSignature = OSType(UInt(bitPattern: userData))
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr, hkID.signature == expectedSignature else {
                    return OSStatus(eventNotHandledErr)
                }

                let triggerID = hkID.id
                let triggerSignature = hkID.signature
                Task { @MainActor in
                    HotkeyManager.instances[triggerSignature]?.value?.handlers[triggerID]?()
                }
                return noErr
            },
            1,
            &eventSpec,
            signatureTag,
            &installedRef
        )
        guard status == noErr, let installedRef else {
            DiagnosticLogger.shared.log(
                "hotkey",
                "installHandlerFailed",
                details: "status=\(status) signature=\(self.signature)"
            )
            return false
        }

        self.eventHandlerRef = installedRef
        Self.instances[signature] = WeakBox(self)
        return true
    }
}
