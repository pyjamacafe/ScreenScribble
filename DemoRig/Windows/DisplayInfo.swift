import AppKit
import CoreGraphics
import Foundation
import os

/// Lightweight snapshot of a connected display identified by a persistent hardware UUID when available.
struct DisplayInfo: Identifiable, Equatable, Sendable {
    private static let identifierCache = OSAllocatedUnfairLock<[CGDirectDisplayID: String]>(initialState: [:])

    let id: String
    let displayID: CGDirectDisplayID
    let name: String
    let width: Int
    let height: Int
    let isMain: Bool

    var subtitle: String {
        isMain ? "\(width) × \(height) · Main" : "\(width) × \(height)"
    }

    @MainActor
    static func connectedDisplays() -> [DisplayInfo] {
        let mainID = CGMainDisplayID()
        return NSScreen.screens.map { screen in
            let cgID = displayID(for: screen)
            let persistentID = persistentIdentifier(for: cgID)
            let frame = screen.frame
            return DisplayInfo(
                id: persistentID,
                displayID: cgID,
                name: screen.localizedName,
                width: Int(frame.width.rounded()),
                height: Int(frame.height.rounded()),
                isMain: cgID == mainID
            )
        }
    }

    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    static func persistentIdentifier(for displayID: CGDirectDisplayID) -> String {
        guard displayID != 0 else { return "display-0" }
        if let cached = identifierCache.withLock({ $0[displayID] }) {
            return cached
        }
        let resolved: String
        if let uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let cfStr = CFUUIDCreateString(nil, uuidRef) as String? {
            resolved = cfStr
        } else {
            resolved = "display-\(displayID)"
        }
        identifierCache.withLock { $0[displayID] = resolved }
        return resolved
    }

    static func invalidateCache() {
        identifierCache.withLock { $0.removeAll(keepingCapacity: true) }
    }
}
