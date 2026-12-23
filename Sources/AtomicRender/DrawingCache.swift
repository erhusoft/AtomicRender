#if os(macOS)
import CoreGraphics
import Foundation

/// What takes long to make for drawing, kept up to a limit: what was used longest ago goes first.
///
/// It is emptied when the system runs low on memory.
final class DrawingCache<Key: Hashable, Value>: MemoryUser, @unchecked Sendable {
    private final class Entry {
        let value: Value
        let cost: Int
        var used: Int

        init(value: Value, cost: Int, used: Int) {
            self.value = value
            self.cost = cost
            self.used = used
        }
    }

    /// The most that the costs of all it keeps add up to.
    let limit: Int
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var total = 0
    private var uses = 0

    init(limit: Int) {
        self.limit = limit
        MemoryPressure.empty(self)
    }

    var cost: Int { lock.withLock { total } }
    var count: Int { lock.withLock { entries.count } }

    subscript(key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        uses += 1
        entry.used = uses
        return entry.value
    }

    func keep(_ value: Value, for key: Key, cost: Int) {
        lock.lock()
        defer { lock.unlock() }
        uses += 1
        let entry = Entry(value: value, cost: cost, used: uses)
        total += cost - (entries.updateValue(entry, forKey: key)?.cost ?? 0)
        guard total > limit else { return }
        // Some room is made, so that this is not done for each one that comes.
        for (key, old) in entries.sorted(by: { $0.value.used < $1.value.used }) where total > limit / 4 * 3 && old !== entry {
            entries[key] = nil
            total -= old.cost
        }
    }

    func releaseMemory() {
        lock.lock()
        defer { lock.unlock() }
        entries = [:]
        total = 0
    }
}

/// Something that can let go of memory, and take it again later.
protocol MemoryUser: AnyObject, Sendable {
    func releaseMemory()
}

/// Tells when the system runs low on memory.
enum MemoryPressure {
    private struct User {
        weak var value: (any MemoryUser)?
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var users: [User] = []
    private nonisolated(unsafe) static var source: (any DispatchSourceMemoryPressure)?

    /// Has `user` let go of what it keeps whenever there is little memory left.
    static func empty(_ user: any MemoryUser) {
        lock.lock()
        defer { lock.unlock() }
        users.removeAll { $0.value == nil }
        users.append(User(value: user))
        guard source == nil else { return }
        let made = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        made.setEventHandler { releaseAll() }
        made.activate()
        source = made
    }

    static func releaseAll() {
        for user in lock.withLock({ users }) { user.value?.releaseMemory() }
    }
}

extension CGImage {
    /// The memory its pixels take.
    var byteCount: Int { bytesPerRow * height }
}
#endif
