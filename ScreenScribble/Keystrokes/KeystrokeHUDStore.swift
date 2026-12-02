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

/// Event-driven store for visible keystroke pills with per-entry async expiry tasks (zero polling timers).
@MainActor
@Observable
final class KeystrokeHUDStore {
    private(set) var entries: [KeystrokeEntry] = []

    @ObservationIgnored private var expiryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var onEntriesChanged: (() -> Void)?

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
                expiryTasks.removeValue(forKey: removed.id)?.cancel()
            }
            entries.removeFirst(overflow)
        }

        if scheduleExpiry {
            scheduleRemoval(for: entry.id, after: clampedDuration)
        }
        onEntriesChanged?()
    }

    func applyLimit(maxCount: Int) {
        let clampedLimit = min(max(maxCount, 1), 10)
        guard entries.count > clampedLimit else { return }
        let overflow = entries.count - clampedLimit
        for removed in entries.prefix(overflow) {
            expiryTasks.removeValue(forKey: removed.id)?.cancel()
        }
        entries.removeFirst(overflow)
        onEntriesChanged?()
    }

    func clear() {
        cancelAllExpiryTasks()
        guard !entries.isEmpty else { return }
        entries.removeAll()
        onEntriesChanged?()
    }

    private func scheduleRemoval(for id: UUID, after duration: Double) {
        expiryTasks.removeValue(forKey: id)?.cancel()
        expiryTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.removeEntry(id: id)
        }
    }

    private func removeEntry(id: UUID) {
        expiryTasks.removeValue(forKey: id)
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries.remove(at: idx)
            onEntriesChanged?()
        }
    }

    private func cancelAllExpiryTasks() {
        for task in expiryTasks.values {
            task.cancel()
        }
        expiryTasks.removeAll()
    }
}
