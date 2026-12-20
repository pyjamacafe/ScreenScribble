import AppKit
import Foundation
import Observation
import os

/// Opt-in, zero-overhead-when-disabled diagnostic logger for troubleshooting Sidecar/iPad touch,
/// Apple Pencil, Focus spotlight, and overlay lifecycle issues.
///
/// Writes structured, timestamped lines asynchronously to `~/ScreenScribble-diagnostics.log`
/// with automatic size rotation so it never blocks the main thread or fills disk space.
@MainActor
@Observable
final class DiagnosticLogger {
    static let shared = DiagnosticLogger()

    static let defaultLogDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser

    private static let maxLogFileBytes: UInt64 = 10 * 1024 * 1024 // 10 MB
    private static let highFrequencyThrottleInterval: TimeInterval = 0.05 // ~20 Hz for steady-state drags/moves
    private nonisolated static let maxPendingWrites: Int = 2048
    private nonisolated static let statCheckIntervalWrites: Int = 64

    private struct ContinuousThrottleEntry {
        var lastTime: TimeInterval
        var lastSubtypeRaw: Int16?
        var lastWindowNumber: Int
        var droppedCount: Int
    }

    private struct BacklogState {
        var pendingCount: Int = 0
        var droppedCount: Int = 0
    }

    /// Queue-isolated log file writer accessed exclusively on `DiagnosticLogger.writeQueue`.
    private final class FileWriter: @unchecked Sendable {
        let dirURL: URL
        let fileURL: URL
        let rotatedURL: URL
        let maxBytes: UInt64

        private var fileHandle: FileHandle?
        private var currentFileSize: UInt64 = 0
        private var currentInode: UInt64?
        private var writesSinceStatCheck: Int = 0
        private lazy var isoFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = .current
            return formatter
        }()

        init(dirURL: URL, fileURL: URL, rotatedURL: URL, maxBytes: UInt64) {
            self.dirURL = dirURL
            self.fileURL = fileURL
            self.rotatedURL = rotatedURL
            self.maxBytes = maxBytes
        }

        deinit {
            close()
        }

        func close() {
            if let handle = fileHandle {
                try? handle.close()
                fileHandle = nil
            }
            currentInode = nil
            writesSinceStatCheck = 0
        }

        func clear() {
            close()
            let fm = FileManager.default
            try? fm.removeItem(at: fileURL)
            try? fm.removeItem(at: rotatedURL)
            currentFileSize = 0
        }

        func currentFileSizeString() -> String {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let size = attrs[.size] as? UInt64,
                  size > 0 else {
                return "Empty"
            }
            return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        }

        func prepareForReveal() -> Bool {
            let fm = FileManager.default
            if fm.fileExists(atPath: fileURL.path) {
                return true
            }
            try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            return false
        }

        func write(date: Date, category: String, event: String, details: String, droppedCount: Int) {
            let timestamp = isoFormatter.string(from: date)
            var output = ""
            if droppedCount > 0 {
                output += "\(timestamp) [logger] dropped count=\(droppedCount) reason=backlogCap\n"
            }
            if details.isEmpty {
                output += "\(timestamp) [\(category)] \(event)\n"
            } else {
                output += "\(timestamp) [\(category)] \(event) \(details)\n"
            }
            guard let data = output.data(using: .utf8) else { return }

            let fm = FileManager.default
            if fileHandle != nil && writesSinceStatCheck >= DiagnosticLogger.statCheckIntervalWrites {
                writesSinceStatCheck = 0
                if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                   let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value {
                    if let currentInode, currentInode != inode {
                        close()
                    } else if let size = attrs[.size] as? UInt64 {
                        currentFileSize = size
                    }
                } else {
                    close()
                }
            }

            if fileHandle != nil && currentFileSize >= maxBytes {
                rotateLocked(fm: fm)
            }

            if fileHandle == nil {
                guard openHandleLocked(fm: fm) else { return }
            }

            guard let handle = fileHandle else { return }
            do {
                try handle.write(contentsOf: data)
                currentFileSize += UInt64(data.count)
                writesSinceStatCheck += 1
            } catch {
                close()
                if openHandleLocked(fm: fm), let retryHandle = fileHandle {
                    do {
                        try retryHandle.write(contentsOf: data)
                        currentFileSize += UInt64(data.count)
                        writesSinceStatCheck += 1
                    } catch {
                        close()
                    }
                }
            }
        }

        private func openHandleLocked(fm: FileManager) -> Bool {
            if !fm.fileExists(atPath: dirURL.path) {
                try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            }

            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? UInt64,
               size >= maxBytes {
                rotateLocked(fm: fm)
            }

            if !fm.fileExists(atPath: fileURL.path) {
                guard fm.createFile(atPath: fileURL.path, contents: nil) else {
                    return false
                }
            }

            guard let handle = try? FileHandle(forWritingTo: fileURL) else {
                return false
            }

            do {
                let endOffset = try handle.seekToEnd()
                fileHandle = handle
                currentFileSize = endOffset
                let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
                currentInode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
                writesSinceStatCheck = 0
                return true
            } catch {
                try? handle.close()
                return false
            }
        }

        private func rotateLocked(fm: FileManager) {
            close()
            try? fm.removeItem(at: rotatedURL)
            do {
                try fm.moveItem(at: fileURL, to: rotatedURL)
            } catch {
                // Keep log file size strictly bounded even if moveItem fails.
                if let handle = try? FileHandle(forWritingTo: fileURL) {
                    try? handle.truncate(atOffset: 0)
                    try? handle.close()
                } else {
                    _ = fm.createFile(atPath: fileURL.path, contents: nil)
                }
            }
            currentFileSize = 0
            currentInode = nil
            writesSinceStatCheck = 0
        }
    }

    let logDirectoryURL: URL
    let logFileURL: URL
    let rotatedLogFileURL: URL

    private(set) var isEnabled: Bool = false

    @ObservationIgnored private let writeQueue = DispatchQueue(label: "com.screenscribble.diagnostics", qos: .utility)
    @ObservationIgnored private let fileWriter: FileWriter
    @ObservationIgnored private let backlogLock = OSAllocatedUnfairLock(initialState: BacklogState())

    @ObservationIgnored private var localEventMonitor: Any?
    @ObservationIgnored private var notificationObservers: [NSObjectProtocol] = []

    // Per-event-type throttling state so interleaved streams (e.g. Apple Pencil + mouse drag) don't reset each other.
    @ObservationIgnored private var continuousThrottleState: [NSEvent.EventType: ContinuousThrottleEntry] = [:]

    init(logDirectoryURL: URL = DiagnosticLogger.defaultLogDirectoryURL) {
        self.logDirectoryURL = logDirectoryURL
        let fileURL = logDirectoryURL.appendingPathComponent("ScreenScribble-diagnostics.log", isDirectory: false)
        let rotatedURL = logDirectoryURL.appendingPathComponent("ScreenScribble-diagnostics.prev.log", isDirectory: false)
        self.logFileURL = fileURL
        self.rotatedLogFileURL = rotatedURL
        self.fileWriter = FileWriter(
            dirURL: logDirectoryURL,
            fileURL: fileURL,
            rotatedURL: rotatedURL,
            maxBytes: Self.maxLogFileBytes
        )
    }

    isolated deinit {
        if isEnabled {
            flushSuppressedContinuousSummaryIfNeeded()
            resetThrottleState()
        }
        removeMonitors()
        let writer = fileWriter
        writeQueue.sync {
            writer.close()
        }
    }

    // MARK: - Enable / Disable

    func setEnabled(_ enabled: Bool, state: SessionState? = nil, installEventMonitors: Bool = true) {
        guard isEnabled != enabled else { return }

        if enabled {
            isEnabled = true
            resetThrottleState()
            writeSessionHeader(state: state)
            if installEventMonitors {
                installMonitors()
            }
        } else {
            flushSuppressedContinuousSummaryIfNeeded()
            resetThrottleState()
            removeMonitors()
            writeLine(category: "session", event: "stop", details: "diagnosticLogging=false", bypassBacklogCap: true)
            let writer = fileWriter
            writeQueue.async {
                writer.close()
            }
            isEnabled = false
        }
    }

    // MARK: - Public Logging API

    /// Logs a structured diagnostic line. When logging is disabled, `details` is never evaluated.
    func log(_ category: String, _ event: String, details: @autoclosure () -> String = "") {
        guard isEnabled else { return }
        writeLine(category: category, event: event, details: details())
    }

    /// Blocks until all queued log writes have been flushed to disk.
    func flush() {
        writeQueue.sync {}
    }

    func clearLog() {
        let writer = fileWriter
        let backlog = backlogLock
        writeQueue.async {
            backlog.withLock { $0.droppedCount = 0 }
            writer.clear()
        }
        if isEnabled {
            writeLine(category: "session", event: "cleared", details: "log cleared while active", bypassBacklogCap: true)
        }
    }

    func revealLogInFinder() {
        flush()
        let fm = FileManager.default
        if fm.fileExists(atPath: logFileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
        } else {
            try? fm.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(logDirectoryURL)
        }
    }

    /// Asynchronously waits for queued writes to settle on `writeQueue` before revealing the log in Finder
    /// without blocking `@MainActor` (avoids QoS inversion with `.utility` `writeQueue`).
    func revealLogInFinderAsync() async {
        let writer = fileWriter
        let exists = await withCheckedContinuation { continuation in
            writeQueue.async {
                continuation.resume(returning: writer.prepareForReveal())
            }
        }
        if exists {
            NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
        } else {
            NSWorkspace.shared.open(logDirectoryURL)
        }
    }

    func copyLogPathToPasteboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logFileURL.path, forType: .string)
    }

    /// Opens a pre-filled GitHub Issue template in the default browser with app version and macOS details.
    static func openNewGitHubIssue() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let body = """
        **Describe the issue**
        <!-- What happened and what did you expect? -->

        **Steps to reproduce**
        1. 
        2. 

        **Environment**
        - ScreenScribble: v\(version) (build \(build))
        - macOS: \(osVersion)

        **Debug Log**
        <!-- Please attach ~/ScreenScribble-diagnostics.log (enable "Debug Mode" in Settings -> General -> Debug Mode or the menu bar, reproduce the issue, then click Reveal Debug Log). -->
        """

        var components = URLComponents(string: "https://github.com/pyjamacafe/ScreenScribble/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "body", value: body)
        ]
        if let url = components?.url {
            NSWorkspace.shared.open(url)
        }
    }

    var currentLogFileSizeString: String {
        flush()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attrs[.size] as? UInt64,
              size > 0 else {
            return "Empty"
        }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// Reads the log file size asynchronously on `writeQueue` (after any previously queued writes)
    /// without blocking `@MainActor` via `writeQueue.sync`.
    func loadLogFileSizeString() async -> String {
        let writer = fileWriter
        return await withCheckedContinuation { continuation in
            writeQueue.async {
                continuation.resume(returning: writer.currentFileSizeString())
            }
        }
    }

    // MARK: - Session Header

    private func writeSessionHeader(state: SessionState?) {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        writeLine(
            category: "session",
            event: "start",
            details: "version=v\(version) build=\(build) os=\"\(osVersion)\"",
            bypassBacklogCap: true
        )

        let displays = NSScreen.screens.enumerated().map { idx, screen -> String in
            let id = DisplayInfo.displayID(for: screen)
            let f = screen.frame
            let isMain = (screen == NSScreen.main)
            return "#\(idx)(id=\(id) name=\"\(screen.localizedName)\" frame=(\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height))) scale=\(screen.backingScaleFactor) main=\(isMain))"
        }
        writeLine(category: "display", event: "snapshot", details: "count=\(displays.count) " + displays.joined(separator: " "))

        if let state {
            writeLine(
                category: "state",
                event: "snapshot",
                details: "overlay=\(state.isOverlayVisible) tool=\(state.activeTool.rawValue) board=\(state.boardMode.rawValue) pencilOnly=\(state.pencilOnlyMode) autoClear=\(state.autoClearOnHide) toolbar=\(state.isToolbarVisible) excludedDisplays=\(state.excludedDisplayIDs.count)"
            )
        }
    }

    // MARK: - Event & Notification Monitors (Installed ONLY when enabled)

    private func installMonitors() {
        removeMonitors()

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            self?.recordLocalNSEvent(event)
            return event
        }

        let nc = NotificationCenter.default
        let names: [(Notification.Name, String)] = [
            (NSWindow.didBecomeKeyNotification, "window.didBecomeKey"),
            (NSWindow.didResignKeyNotification, "window.didResignKey"),
            (NSWindow.didChangeScreenNotification, "window.didChangeScreen"),
            (NSApplication.didBecomeActiveNotification, "app.didBecomeActive"),
            (NSApplication.didResignActiveNotification, "app.didResignActive"),
            (NSApplication.didChangeScreenParametersNotification, "app.didChangeScreenParameters")
        ]

        for (name, label) in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                nonisolated(unsafe) let notification = note
                MainActor.assumeIsolated {
                    let detail = Self.describeNotification(notification)
                    self?.log("notify", label, details: detail)
                }
            }
            notificationObservers.append(token)
        }
    }

    private func removeMonitors() {
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        let nc = NotificationCenter.default
        for token in notificationObservers {
            nc.removeObserver(token)
        }
        notificationObservers.removeAll()
    }

    private static func describeNotification(_ note: Notification) -> String {
        if let window = note.object as? NSWindow {
            let cls = String(describing: type(of: window))
            let screenName = window.screen?.localizedName ?? "none"
            let displayID = window.screen.map(DisplayInfo.displayID(for:)) ?? 0
            return "win=\(cls)#\(window.windowNumber) isKey=\(window.isKeyWindow) ignoresMouse=\(window.ignoresMouseEvents) screen=\"\(screenName)\"(id=\(displayID))"
        }
        return ""
    }

    // MARK: - NSEvent Formatting & Smart Throttling

    private func recordLocalNSEvent(_ event: NSEvent) {
        guard isEnabled else { return }
        if Self.isIgnoredTrackingNoiseEventType(event.type) {
            return
        }

        let isContinuous = Self.isContinuousEventType(event.type)
        let subtypeRaw: Int16? = Self.supportsSubtype(event.type) ? event.subtype.rawValue : nil
        let winNum = event.windowNumber

        if isContinuous {
            if var entry = continuousThrottleState[event.type] {
                let sameStream = (entry.lastSubtypeRaw == subtypeRaw) && (entry.lastWindowNumber == winNum)
                let dt = event.timestamp - entry.lastTime
                if sameStream && dt >= 0 && dt < Self.highFrequencyThrottleInterval {
                    entry.droppedCount += 1
                    continuousThrottleState[event.type] = entry
                    return
                }
                if entry.droppedCount > 0 {
                    writeLine(
                        category: "nsevent",
                        event: "throttled",
                        details: "type=\(Self.eventTypeName(event.type)) skipped=\(entry.droppedCount)"
                    )
                }
            }
            continuousThrottleState[event.type] = ContinuousThrottleEntry(
                lastTime: event.timestamp,
                lastSubtypeRaw: subtypeRaw,
                lastWindowNumber: winNum,
                droppedCount: 0
            )
        } else {
            flushSuppressedContinuousSummaryIfNeeded()
            resetThrottleState()
        }

        let formatted = Self.formatNSEvent(event)
        writeLine(category: "nsevent", event: Self.eventTypeName(event.type), details: formatted)
    }

    private func flushSuppressedContinuousSummaryIfNeeded() {
        let typesWithDrops = continuousThrottleState
            .filter { $0.value.droppedCount > 0 }
            .keys
            .sorted { $0.rawValue < $1.rawValue }
        for type in typesWithDrops {
            guard var entry = continuousThrottleState[type], entry.droppedCount > 0 else { continue }
            let count = entry.droppedCount
            entry.droppedCount = 0
            continuousThrottleState[type] = entry
            writeLine(category: "nsevent", event: "throttled", details: "type=\(Self.eventTypeName(type)) skipped=\(count)")
        }
    }

    private func resetThrottleState() {
        continuousThrottleState.removeAll()
    }

    private static func isIgnoredTrackingNoiseEventType(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .cursorUpdate, .mouseEntered, .mouseExited, .periodic, .appKitDefined:
            return true
        default:
            return false
        }
    }

    private static func isContinuousEventType(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .tabletPoint, .scrollWheel, .gesture, .directTouch, .magnify, .rotate, .pressure:
            return true
        default:
            return false
        }
    }

    static func supportsSubtype(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .mouseMoved,
             .appKitDefined, .systemDefined, .applicationDefined:
            return true
        default:
            return false
        }
    }

    /// Safely formats an `NSEvent` into a compact single-line diagnostic string without accessing
    /// event-type-restricted AppKit properties (which would raise NSInternalInconsistencyException).
    static func formatNSEvent(_ event: NSEvent) -> String {
        var parts: [String] = []
        parts.reserveCapacity(12)

        parts.append(String(format: "ts=%.3f", event.timestamp))

        if supportsSubtype(event.type) {
            parts.append("sub=\(subtypeName(event.subtype))(\(event.subtype.rawValue))")
        }

        let winLabel: String
        if let win = event.window {
            let cls = String(describing: type(of: win))
            let displayID = win.screen.map(DisplayInfo.displayID(for:)) ?? 0
            winLabel = "\(cls)#\(win.windowNumber)(d=\(displayID),key=\(win.isKeyWindow))"
        } else {
            winLabel = "nil#\(event.windowNumber)"
        }
        parts.append("win=\(winLabel)")

        let loc = event.locationInWindow
        let screenLoc = NSEvent.mouseLocation
        parts.append(String(format: "loc=(%.1f,%.1f)", loc.x, loc.y))
        parts.append(String(format: "scr=(%.1f,%.1f)", screenLoc.x, screenLoc.y))

        let mods = formatModifiers(event.modifierFlags)
        if !mods.isEmpty {
            parts.append("mods=\(mods)")
        }

        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            parts.append("btn=\(event.buttonNumber)")
            parts.append("clicks=\(event.clickCount)")
            parts.append(String(format: "p=%.2f", event.pressure))
            if event.subtype == .tabletPoint {
                parts.append("devID=\(event.deviceID)")
                parts.append(String(format: "tilt=(%.2f,%.2f)", event.tilt.x, event.tilt.y))
            } else if event.subtype == .tabletProximity {
                parts.append("entering=\(event.isEnteringProximity)")
                parts.append("devType=\(event.pointingDeviceType.rawValue)")
                parts.append("ptDevID=\(event.pointingDeviceID)")
                parts.append("devID=\(event.deviceID)")
            }

        case .tabletPoint:
            parts.append(String(format: "p=%.2f", event.pressure))
            parts.append("devID=\(event.deviceID)")
            parts.append(String(format: "tilt=(%.2f,%.2f)", event.tilt.x, event.tilt.y))

        case .tabletProximity:
            parts.append("entering=\(event.isEnteringProximity)")
            parts.append("devType=\(event.pointingDeviceType.rawValue)")
            parts.append("ptDevID=\(event.pointingDeviceID)")
            parts.append("devID=\(event.deviceID)")
            parts.append("vendor=\(event.vendorID)")
            parts.append("cap=\(event.capabilityMask)")

        case .scrollWheel:
            parts.append(String(format: "d=(%.2f,%.2f)", event.scrollingDeltaX, event.scrollingDeltaY))
            parts.append("precise=\(event.hasPreciseScrollingDeltas)")
            parts.append("phase=\(phaseName(event.phase))")
            parts.append("momentum=\(phaseName(event.momentumPhase))")

        case .keyDown, .keyUp:
            // Privacy-safe: log keyCode & repeat flag only (never raw typed text).
            parts.append("keyCode=\(event.keyCode)")
            parts.append("repeat=\(event.isARepeat)")

        case .flagsChanged:
            parts.append("keyCode=\(event.keyCode)")

        case .magnify:
            parts.append(String(format: "mag=%.3f", event.magnification))
            parts.append("phase=\(phaseName(event.phase))")

        case .rotate:
            parts.append(String(format: "rot=%.3f", event.rotation))
            parts.append("phase=\(phaseName(event.phase))")

        case .swipe, .beginGesture, .endGesture:
            parts.append("phase=\(phaseName(event.phase))")

        case .gesture, .directTouch:
            let touches = event.touches(matching: .any, in: nil)
            parts.append("touches=\(touches.count)")
            if !touches.isEmpty {
                let summary = touches.prefix(6).map { touch in
                    "\(touchPhaseName(touch.phase))@(\(String(format: "%.2f,%.2f", touch.normalizedPosition.x, touch.normalizedPosition.y)))"
                }.joined(separator: ",")
                parts.append("t=[\(summary)]")
            }

        case .pressure:
            parts.append("stage=\(event.stage)")
            parts.append(String(format: "p=%.2f", event.pressure))

        default:
            break
        }

        return parts.joined(separator: " ")
    }

    static func eventTypeName(_ type: NSEvent.EventType) -> String {
        switch type {
        case .leftMouseDown: return "leftMouseDown"
        case .leftMouseUp: return "leftMouseUp"
        case .rightMouseDown: return "rightMouseDown"
        case .rightMouseUp: return "rightMouseUp"
        case .mouseMoved: return "mouseMoved"
        case .leftMouseDragged: return "leftMouseDragged"
        case .rightMouseDragged: return "rightMouseDragged"
        case .mouseEntered: return "mouseEntered"
        case .mouseExited: return "mouseExited"
        case .keyDown: return "keyDown"
        case .keyUp: return "keyUp"
        case .flagsChanged: return "flagsChanged"
        case .appKitDefined: return "appKitDefined"
        case .systemDefined: return "systemDefined"
        case .applicationDefined: return "applicationDefined"
        case .periodic: return "periodic"
        case .cursorUpdate: return "cursorUpdate"
        case .scrollWheel: return "scrollWheel"
        case .tabletPoint: return "tabletPoint"
        case .tabletProximity: return "tabletProximity"
        case .otherMouseDown: return "otherMouseDown"
        case .otherMouseUp: return "otherMouseUp"
        case .otherMouseDragged: return "otherMouseDragged"
        case .gesture: return "gesture"
        case .magnify: return "magnify"
        case .swipe: return "swipe"
        case .rotate: return "rotate"
        case .beginGesture: return "beginGesture"
        case .endGesture: return "endGesture"
        case .smartMagnify: return "smartMagnify"
        case .quickLook: return "quickLook"
        case .pressure: return "pressure"
        case .directTouch: return "directTouch"
        case .changeMode: return "changeMode"
        case .mouseCancelled: return "mouseCancelled"
        @unknown default: return "unknown(\(type.rawValue))"
        }
    }

    private static func subtypeName(_ subtype: NSEvent.EventSubtype) -> String {
        switch subtype {
        case .mouseEvent: return "mouse"
        case .tabletPoint: return "tabletPoint"
        case .tabletProximity: return "tabletProximity"
        case .touch: return "touch"
        default: return "sub\(subtype.rawValue)"
        }
    }

    private static func formatModifiers(_ flags: NSEvent.ModifierFlags) -> String {
        var result = ""
        if flags.contains(.control) { result += "C" }
        if flags.contains(.option) { result += "O" }
        if flags.contains(.shift) { result += "S" }
        if flags.contains(.command) { result += "M" }
        if flags.contains(.function) { result += "Fn" }
        return result
    }

    private static func phaseName(_ phase: NSEvent.Phase) -> String {
        if phase.isEmpty { return "none" }
        var items: [String] = []
        if phase.contains(.began) { items.append("began") }
        if phase.contains(.stationary) { items.append("stationary") }
        if phase.contains(.changed) { items.append("changed") }
        if phase.contains(.ended) { items.append("ended") }
        if phase.contains(.cancelled) { items.append("cancelled") }
        if phase.contains(.mayBegin) { items.append("mayBegin") }
        return items.joined(separator: "|")
    }

    private static func touchPhaseName(_ phase: NSTouch.Phase) -> String {
        if phase.contains(.began) { return "B" }
        if phase.contains(.moved) { return "M" }
        if phase.contains(.stationary) { return "S" }
        if phase.contains(.ended) { return "E" }
        if phase.contains(.cancelled) { return "X" }
        return "?"
    }

    // MARK: - Async File Writer with Size Rotation

    private func writeLine(category: String, event: String, details: String, bypassBacklogCap: Bool = false) {
        let shouldEnqueue = backlogLock.withLock { state -> Bool in
            if !bypassBacklogCap && state.pendingCount >= Self.maxPendingWrites {
                state.droppedCount += 1
                return false
            }
            state.pendingCount += 1
            return true
        }
        guard shouldEnqueue else { return }

        let now = Date()
        let writer = fileWriter
        let backlog = backlogLock
        writeQueue.async {
            let dropped = backlog.withLock { state -> Int in
                state.pendingCount = max(0, state.pendingCount - 1)
                let count = state.droppedCount
                state.droppedCount = 0
                return count
            }
            writer.write(date: now, category: category, event: event, details: details, droppedCount: dropped)
        }
    }
}
