import Foundation
import Observation

struct KeystrokeEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let label: String
    let createdAt: Date

    init(id: UUID = UUID(), label: String, createdAt: Date = Date()) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
    }

    var displayText: String { label }
}

/// Event-driven store for visible keystroke pills backed by a single coalesced expiry task (zero polling timers).
@MainActor
@Observable
final class KeystrokeHUDStore {
    private static let expiryCoalesceWindow: Duration = .milliseconds(16)

    private(set) var entries: [KeystrokeEntry] = []
    private(set) var revision: UInt64 = 0

    @ObservationIgnored private var expiryDeadlines: [UUID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var nextExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledWakeup: ContinuousClock.Instant?
    @ObservationIgnored var onEntriesChanged: (() -> Void)?

    isolated deinit {
        cancelAllExpiryTasks()
    }

    func record(
        label: String,
        maxCount: Int,
        duration: Double,
        now: Date = Date(),
        scheduleExpiry: Bool = true
    ) {
        let clampedLimit = min(max(maxCount, 1), 10)
        let clampedDuration = min(max(duration, 0.5), 5.0)

        let entry = KeystrokeEntry(label: label, createdAt: now)
        entries.append(entry)
        if entries.count > clampedLimit {
            let overflow = entries.count - clampedLimit
            for removed in entries.prefix(overflow) {
                expiryDeadlines.removeValue(forKey: removed.id)
            }
            entries.removeFirst(overflow)
        }

        if scheduleExpiry {
            expiryDeadlines[entry.id] = ContinuousClock.now.advanced(by: .seconds(clampedDuration))
        }
        rescheduleNextExpiry()
        revision &+= 1
        onEntriesChanged?()
    }

    func applyLimit(maxCount: Int) {
        let clampedLimit = min(max(maxCount, 1), 10)
        guard entries.count > clampedLimit else { return }
        let overflow = entries.count - clampedLimit
        for removed in entries.prefix(overflow) {
            expiryDeadlines.removeValue(forKey: removed.id)
        }
        entries.removeFirst(overflow)
        rescheduleNextExpiry()
        revision &+= 1
        onEntriesChanged?()
    }

    func clear() {
        cancelAllExpiryTasks()
        guard !entries.isEmpty else { return }
        entries.removeAll()
        revision &+= 1
        onEntriesChanged?()
    }

    private func rescheduleNextExpiry() {
        guard let earliest = expiryDeadlines.values.min() else {
            nextExpiryTask?.cancel()
            nextExpiryTask = nil
            scheduledWakeup = nil
            return
        }
        if nextExpiryTask != nil && scheduledWakeup == earliest {
            return
        }
        nextExpiryTask?.cancel()
        scheduledWakeup = earliest
        nextExpiryTask = Task { [weak self] in
            try? await Task.sleep(until: earliest, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.drainExpiredEntries()
        }
    }

    private func drainExpiredEntries() {
        nextExpiryTask = nil
        scheduledWakeup = nil
        let cutoff = ContinuousClock.now.advanced(by: Self.expiryCoalesceWindow)

        var removedAny = false
        entries.removeAll { entry in
            guard let expiresAt = expiryDeadlines[entry.id], expiresAt <= cutoff else {
                return false
            }
            expiryDeadlines.removeValue(forKey: entry.id)
            removedAny = true
            return true
        }

        if removedAny {
            revision &+= 1
            onEntriesChanged?()
        }
        rescheduleNextExpiry()
    }

    private func cancelAllExpiryTasks() {
        nextExpiryTask?.cancel()
        nextExpiryTask = nil
        scheduledWakeup = nil
        expiryDeadlines.removeAll()
    }
}
