import AppKit
import Foundation

/// Cleanly restarts the running ScreenScribble.app bundle via a detached shell helper.
@MainActor
enum AppRelauncher {
    typealias HelperHandle = @MainActor () -> Void
    typealias HelperSpawner = @MainActor (_ pid: Int32, _ appPath: String) throws -> HelperHandle

    private(set) static var isRelaunching = false

    static func relaunch(
        spawnHelper: HelperSpawner? = nil,
        terminateApp: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) },
        isDeferredTerminationPending: @escaping @MainActor () -> Bool = { false },
        onCancelled: (@MainActor () -> Void)? = nil
    ) {
        guard !isRelaunching else { return }
        isRelaunching = true

        let appPath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        let spawner = spawnHelper ?? Self.defaultSpawnHelper

        do {
            let cancelHelper = try spawner(pid, appPath)
            terminateApp()
            // When `prepareForTermination()` has already completed, `applicationShouldTerminate` returns
            // `.terminateNow` and `NSApplication.terminate(nil)` exits synchronously without returning.
            // Returning here when no `.terminateLater` reply is pending means termination was vetoed
            // (e.g. an open modal session/sheet) or intercepted in tests.
            if !isDeferredTerminationPending() {
                cancelHelper()
                isRelaunching = false
                onCancelled?()
            }
        } catch {
            if spawnHelper != nil {
                isRelaunching = false
                onCancelled?()
                return
            }
            // Fallback: attempt direct open if spawning helper fails
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, openError in
                let succeeded = (openError == nil)
                Task { @MainActor in
                    if succeeded {
                        terminateApp()
                        // If termination was blocked after fallback launch, reset flag so future quit/restarts recover.
                        isRelaunching = false
                        onCancelled?()
                    } else {
                        isRelaunching = false
                        onCancelled?()
                    }
                }
            }
        }
    }

    private static func defaultSpawnHelper(pid: Int32, appPath: String) throws -> HelperHandle {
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
        try process.run()
        return {
            if process.isRunning {
                process.terminate()
            }
        }
    }
}
