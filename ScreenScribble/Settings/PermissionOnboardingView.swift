import AppKit
import SwiftUI

/// First-install Liquid Glass onboarding sheet/window that checks and requests macOS Accessibility
/// permission once up front with one-click Restart support.
struct PermissionOnboardingView: View {
    @Bindable var state: SessionState
    @Bindable var keystrokeMonitor: KeystrokeMonitor
    var onDismiss: () -> Void
    @State private var isResetting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "scribble.variable")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 54, height: 54)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to ScreenScribble")
                        .font(.title2.weight(.semibold))
                    Text("Optional setup: grant Accessibility access if you want live keystrokes shown across all apps.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 10) {
                permissionRow(
                    title: "Device Control & Data Access (Accessibility)",
                    subtitle: "Why it's needed: lets ScreenScribble display the keys and shortcuts you press while typing in other apps (passwords are always hidden automatically).\nWithout this permission: Show Keystrokes won't appear in other apps. Drawing, Whiteboard, Camera, Virtual Screen, and Recording still work normally.",
                    granted: keystrokeMonitor.hasAccessibility,
                    buttonTitle: "Open…"
                ) {
                    keystrokeMonitor.openAccessibilitySettings()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("Not seeing ScreenScribble or toggle not working?")
                        .font(.caption.weight(.semibold))
                }
                Text("Ad-hoc signed updates invalidate old macOS privacy entries. Click **Reset Stale Entries** below (or remove old entries with **-** and add **/Applications/ScreenScribble.app** via **+**), toggle it ON, then click **Restart App**.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button(isResetting ? "Resetting…" : "Reset Stale Entries") {
                        isResetting = true
                        Task {
                            await keystrokeMonitor.resetStalePermissionsAndRePrompt()
                            isResetting = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isResetting)

                    Button("Copy TCC Reset Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(KeystrokeMonitor.tccResetTerminalCommand(), forType: .string)
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button("Reveal App") {
                    keystrokeMonitor.revealAppInFinder()
                }
                .buttonStyle(.bordered)

                Button("Restart App") {
                    state.hasCompletedOnboarding = true
                    state.flushPendingPersistence()
                    AppRelauncher.relaunch()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button(keystrokeMonitor.hasPermission ? "Done" : "Skip for Now") {
                    state.hasCompletedOnboarding = true
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 490)
        .onAppear {
            // Trigger native macOS TCC registration/prompts for all permissions at once on first install.
            keystrokeMonitor.requestPermissions()
        }
        .task {
            while !Task.isCancelled && !keystrokeMonitor.hasAccessibility {
                try? await Task.sleep(for: .seconds(1.2))
                keystrokeMonitor.refreshPermissionStatus()
            }
        }
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(granted ? .green : .orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            if granted {
                Text("Granted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            } else {
                Button(buttonTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Manages presenting the one-time first-install permissions window cleanly for an LSUIElement menu bar app.
@MainActor
final class PermissionOnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func present(state: SessionState, keystrokeMonitor: KeystrokeMonitor) {
        if let existing = window {
            NSApplication.shared.activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = PermissionOnboardingView(
            state: state,
            keystrokeMonitor: keystrokeMonitor
        ) { [weak self] in
            self?.close()
        }

        let hosting = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "ScreenScribble Setup"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.level = .floating
        self.window = win

        NSApplication.shared.activate()
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        let current = window
        window = nil
        current?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, closing === window {
            window = nil
        }
    }
}
