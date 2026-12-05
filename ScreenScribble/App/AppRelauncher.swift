import AppKit
import Foundation

/// Cleanly restarts the running ScreenScribble.app bundle via a detached shell helper.
@MainActor
enum AppRelauncher {
    private static var isRelaunching = false

    static func relaunch() {
        guard !isRelaunching else { return }
        isRelaunching = true

        let appPath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier

        let script = """
        PID="$1"
        APP="$2"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 100 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        if kill -0 "$PID" 2>/dev/null; then exit 0; fi
        /usr/bin/open -n "$APP"
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = ["/bin/sh", "-c", script, "relaunch", "\(pid)", appPath]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            NSApplication.shared.terminate(nil)
        } catch {
            // Fallback: attempt direct open if spawning helper fails
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, openError in
                let succeeded = (openError == nil)
                Task { @MainActor in
                    if succeeded {
                        NSApplication.shared.terminate(nil)
                    } else {
                        isRelaunching = false
                    }
                }
            }
        }
    }
}
