import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Coordinates a single active local keyDown capture monitor across all shortcut and ignored-keystroke
/// recorders so concurrent monitors can never stack, Carbon global hotkeys are suspended while recording,
/// `Esc` / window resign-key / app deactivation cancel cleanly, and deallocation never leaks a monitor.
@MainActor
final class HotkeyCaptureSession {
    static let shared = HotkeyCaptureSession()

    private var activeToken: UUID?
    private var keyDownMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?
    private var onCancelActive: (@MainActor () -> Void)?
    private var onSuspendHotkeys: ((Bool) -> Void)?
    private var didSuspendHotkeys: Bool = false

    isolated deinit {
        tearDownMonitorAndObservers()
        resumeHotkeysIfNeeded()
        activeToken = nil
        onCancelActive = nil
    }

    /// Starts capturing local `.keyDown` events, cancelling any previously active recorder first.
    /// Return `true` from `onKeyDown` when capture is complete (accepted), or `false` to keep listening.
    /// Pressing `Escape` cancels the active capture automatically.
    @discardableResult
    func begin(
        onSuspendGlobalHotkeys: ((Bool) -> Void)? = nil,
        onKeyDown: @escaping @MainActor (NSEvent) -> Bool,
        onCancel: @escaping @MainActor () -> Void
    ) -> UUID {
        cancelActive()

        let token = UUID()
        activeToken = token
        onCancelActive = onCancel
        onSuspendHotkeys = onSuspendGlobalHotkeys

        if let onSuspendGlobalHotkeys {
            didSuspendHotkeys = true
            onSuspendGlobalHotkeys(true)
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.activeToken == token else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                self.cancel(token: token)
                return nil
            }
            if onKeyDown(event) {
                self.finish(token: token)
            }
            return nil
        }

        let nc = NotificationCenter.default
        let targetWindow = NSApplication.shared.keyWindow
        resignKeyObserver = nc.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: targetWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel(token: token)
            }
        }
        resignActiveObserver = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel(token: token)
            }
        }

        return token
    }

    func cancel(token: UUID) {
        guard activeToken == token else { return }
        cancelActive()
    }

    func cancelActive() {
        let cancelHandler = onCancelActive
        activeToken = nil
        onCancelActive = nil
        tearDownMonitorAndObservers()
        resumeHotkeysIfNeeded()
        cancelHandler?()
    }

    private func finish(token: UUID) {
        guard activeToken == token else { return }
        activeToken = nil
        onCancelActive = nil
        tearDownMonitorAndObservers()
        resumeHotkeysIfNeeded()
    }

    private func tearDownMonitorAndObservers() {
        if let monitor = keyDownMonitor {
            NSEvent.removeMonitor(monitor)
            keyDownMonitor = nil
        }
        let nc = NotificationCenter.default
        if let resignKeyObserver {
            nc.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        if let resignActiveObserver {
            nc.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    private func resumeHotkeysIfNeeded() {
        guard didSuspendHotkeys else {
            onSuspendHotkeys = nil
            return
        }
        let callback = onSuspendHotkeys
        didSuspendHotkeys = false
        onSuspendHotkeys = nil
        callback?(false)
    }
}

/// Lightweight native shortcut capture pill supporting both modifier combos (e.g. ⌘⇧A, ⌘,)
/// and single-key canvas shortcuts (e.g. P, S, E, F, W, T, C, Tab, ⌫).
struct HotkeyRecorderView: View {
    @Binding var shortcut: KeyShortcut
    var defaultShortcut: KeyShortcut = .defaultToggle
    var requiresModifier: Bool = true
    var actionTitle: String? = nil
    var onSuspendGlobalHotkeys: ((Bool) -> Void)? = nil

    @State private var isRecording: Bool = false
    @State private var captureToken: UUID?
    @Namespace private var glassNamespace

    private var recorderAccessibilityLabel: String {
        if let actionTitle, !actionTitle.isEmpty {
            return "\(actionTitle) shortcut"
        }
        return requiresModifier ? "Shortcut recorder" : "Key shortcut recorder"
    }

    private var recorderAccessibilityValue: String {
        if isRecording {
            return requiresModifier
                ? "Recording shortcut, press modifier combination or Escape to cancel"
                : "Recording key, press key or Escape to cancel"
        }
        return shortcut.displayString
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                } label: {
                    Text(isRecording ? (requiresModifier ? "Press Combo…" : "Press Key…") : shortcut.displayString)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .monospaced()
                        .foregroundStyle(isRecording ? Color.white : Color.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4)
                        .frame(minWidth: 74)
                        .glassEffect(
                            isRecording ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                            in: Capsule()
                        )
                        .glassEffectID("recorder-pill", in: glassNamespace)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(recorderAccessibilityLabel)
                .accessibilityValue(recorderAccessibilityValue)
                .accessibilityHint(isRecording ? "Press Escape to cancel" : "Click to record a new shortcut")
                .accessibilityAddTraits(isRecording ? .isSelected : [])

                if shortcut != defaultShortcut {
                    Button {
                        stopRecording()
                        shortcut = defaultShortcut
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .glassEffect(.regular.interactive(), in: Circle())
                            .glassEffectID("recorder-reset", in: glassNamespace)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Reset to default (\(defaultShortcut.displayString))")
                    .accessibilityLabel(
                        actionTitle.map { "Reset \($0) shortcut to default \(defaultShortcut.displayString)" }
                            ?? "Reset shortcut to default \(defaultShortcut.displayString)"
                    )
                }
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        isRecording = true
        captureToken = HotkeyCaptureSession.shared.begin(
            onSuspendGlobalHotkeys: onSuspendGlobalHotkeys,
            onKeyDown: { event in
                let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
                let carbonMods = KeyShortcut.carbonModifiers(from: flags)
                if requiresModifier && carbonMods == 0 && !KeyShortcut.isFunctionKey(event.keyCode) {
                    return false
                }

                shortcut = KeyShortcut(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods)
                captureToken = nil
                isRecording = false
                return true
            },
            onCancel: {
                captureToken = nil
                isRecording = false
            }
        )
    }

    private func stopRecording() {
        if let token = captureToken {
            captureToken = nil
            HotkeyCaptureSession.shared.cancel(token: token)
        }
        isRecording = false
    }
}
