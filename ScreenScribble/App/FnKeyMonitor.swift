import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// Zero-idle-CPU monitor for the physical Fn (Globe) key while the annotation overlay is visible.
/// Uses local + global `.flagsChanged` monitors and only runs a lightweight fallback check when
/// Accessibility is not granted and ScreenScribble may not be the frontmost app.
@MainActor
final class FnKeyMonitor {
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var fallbackTimer: Timer?

    private var isMonitoring: Bool = false
    private var needsGlobalFallback: Bool = false
    private var lastReportedPressed: Bool = false
    private var onStateChange: (@MainActor (Bool) -> Void)?

    func start(needsGlobalFallback: Bool, onStateChange: @escaping @MainActor (Bool) -> Void) {
        stop()
        self.isMonitoring = true
        self.needsGlobalFallback = needsGlobalFallback
        self.onStateChange = onStateChange

        let initialPressed = Self.currentSystemFnPressed()
        self.lastReportedPressed = initialPressed
        if initialPressed {
            onStateChange(true)
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleFlagsChanged(event)
            }
        }

        reconcileFallbackTimer()
    }

    func updateFallbackNeeded(_ needed: Bool) {
        guard isMonitoring else { return }
        needsGlobalFallback = needed
        reconcileFallbackTimer()
    }

    func stop() {
        isMonitoring = false
        needsGlobalFallback = false
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        stopFallbackTimer()
        lastReportedPressed = false
        onStateChange = nil
    }

    // MARK: - Event Handling

    private func handleFlagsChanged(_ event: NSEvent) {
        guard event.keyCode == UInt16(kVK_Function) else { return }
        let pressed = event.modifierFlags.contains(.function)
        reportIfChanged(pressed, source: "flagsChanged")
    }

    private func reportIfChanged(_ pressed: Bool, source: String) {
        guard pressed != lastReportedPressed else { return }
        lastReportedPressed = pressed
        DiagnosticLogger.shared.log("fnkey", "changed", details: "pressed=\(pressed) source=\(source)")
        onStateChange?(pressed)
        reconcileFallbackTimer()
    }

    // MARK: - Smart Zero-Idle Fallback (No Accessibility Prompt Required)

    private func reconcileFallbackTimer() {
        // When Accessibility is granted, global `.flagsChanged` fires natively with zero polling.
        // Otherwise, only poll lightly while the overlay is in pass-through or Fn is currently held.
        let shouldPoll = isMonitoring && !AXIsProcessTrusted() && (needsGlobalFallback || lastReportedPressed)
        if shouldPoll {
            startFallbackTimerIfNeeded()
        } else {
            stopFallbackTimer()
        }
    }

    private func startFallbackTimerIfNeeded() {
        guard fallbackTimer == nil else { return }
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                self.reportIfChanged(Self.currentSystemFnPressed(), source: "fallbackTimer")
            }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private func stopFallbackTimer() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    private static func currentSystemFnPressed() -> Bool {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
    }
}
